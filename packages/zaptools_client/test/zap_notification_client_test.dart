import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zaptools_client/zaptools_client.dart';

/// Minimal in-process notification server implementing the Zaptools wire
/// protocol for integration tests.
class _TestNotificationServer {
  _TestNotificationServer._(this._server) {
    _server.listen(_handleRequest);
  }

  static Future<_TestNotificationServer> start() async {
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return _TestNotificationServer._(httpServer);
  }

  final HttpServer _server;
  final List<WebSocket> _clients = [];
  final Map<WebSocket, Set<String>> _subscriptions = {};
  final StreamController<WebSocket> _connectionsController =
      StreamController<WebSocket>.broadcast(sync: true);
  final StreamController<Map<String, dynamic>> _controlsController =
      StreamController<Map<String, dynamic>>.broadcast(sync: true);

  Uri get url => Uri.parse('ws://127.0.0.1:${_server.port}/');

  /// Completes with the next client socket accepted by the server.
  Future<WebSocket> nextConnection() => _connectionsController.stream.first;

  /// Completes with the next subscribe/unsubscribe control message matching
  /// [eventName] and optionally [channel].
  Future<Map<String, dynamic>> nextControl(
    String eventName, {
    String? channel,
  }) {
    return _controlsController.stream.firstWhere((control) {
      if (control['eventName'] != eventName) return false;
      if (channel == null) return true;
      final payload = control['payload'];
      return payload is Map && payload['channel'] == channel;
    });
  }

  Future<void> _handleRequest(HttpRequest request) async {
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      request.response.statusCode = HttpStatus.upgradeRequired;
      await request.response.close();
      return;
    }

    final WebSocket socket;
    try {
      socket = await WebSocketTransformer.upgrade(request);
    } catch (_) {
      return;
    }

    _clients.add(socket);
    _subscriptions[socket] = <String>{};

    socket.listen(
      (dynamic data) {
        if (data is! String) return;
        final decoded = json.decode(data);
        if (decoded is! Map) return;
        final control = Map<String, dynamic>.from(decoded);
        final eventName = control['eventName'];
        final payload = control['payload'];
        final channel = payload is Map ? payload['channel'] : null;
        if (eventName == '__zap_subscribe' && channel is String) {
          _subscriptions[socket]!.add(channel);
        } else if (eventName == '__zap_unsubscribe' && channel is String) {
          _subscriptions[socket]!.remove(channel);
        }
        _controlsController.add(control);
      },
      onDone: () {
        _clients.remove(socket);
        _subscriptions.remove(socket);
      },
      onError: (Object _) {
        _clients.remove(socket);
        _subscriptions.remove(socket);
      },
    );

    _sendNotification(socket, type: 'status', status: 'connected');
    _connectionsController.add(socket);
  }

  void _sendNotification(
    WebSocket socket, {
    required String type,
    String? status,
    String? channel,
    dynamic payload,
    Map<String, dynamic>? headers,
  }) {
    socket.add(
      json.encode({
        'eventName': '__zap_notification',
        'payload': {
          'type': type,
          'status': status,
          'channel': channel,
          'payload': payload,
          'headers': headers ?? <String, dynamic>{},
        },
      }),
    );
  }

  /// Sends a status notification to a single client.
  void sendStatusTo(
    WebSocket socket,
    String status, {
    dynamic payload,
  }) {
    _sendNotification(
      socket,
      type: 'status',
      status: status,
      payload: payload,
    );
  }

  /// Sends a raw text frame to a single client.
  void sendRaw(WebSocket socket, String data) {
    socket.add(data);
  }

  /// Sends a message notification to every client subscribed to [channel].
  ///
  /// When [channel] is [allChannel] the message is delivered to every
  /// connected client, regardless of subscriptions.
  void sendToChannel(
    String channel, {
    dynamic payload,
    Map<String, dynamic>? headers,
  }) {
    final targets = channel == allChannel
        ? List<WebSocket>.of(_clients)
        : _clients
            .where(
              (socket) => _subscriptions[socket]?.contains(channel) ?? false,
            )
            .toList();
    for (final socket in targets) {
      _sendNotification(
        socket,
        type: 'message',
        channel: channel,
        payload: payload,
        headers: headers,
      );
    }
  }

  Future<void> close() async {
    for (final socket in List<WebSocket>.of(_clients)) {
      try {
        await socket.close();
      } catch (_) {}
    }
    _clients.clear();
    _subscriptions.clear();
    await _connectionsController.close();
    await _controlsController.close();
    await _server.close(force: true);
  }
}

void main() {
  group('NotificationEvent', () {
    test('fromMap parses a message with headers and channel', () {
      final event = NotificationEvent.fromMap({
        'type': 'message',
        'status': null,
        'channel': 'news',
        'payload': {
          'title': 'hello',
        },
        'headers': {'trace': 'abc'},
      });

      expect(event.type, NotificationType.message);
      expect(event.status, isNull);
      expect(event.channel, 'news');
      expect(event.payload, {
        'title': 'hello',
      });
      expect(event.headers, {'trace': 'abc'});
    });

    test('toMap produces the exact protocol keys', () {
      final event = NotificationEvent(
        type: NotificationType.message,
        channel: 'news',
        payload: 'payload',
        headers: {'trace': 'abc'},
      );

      final map = event.toMap();
      expect(map.keys.toSet(), {
        'type',
        'status',
        'channel',
        'payload',
        'headers',
      });
      expect(map, {
        'type': 'message',
        'status': null,
        'channel': 'news',
        'payload': 'payload',
        'headers': {'trace': 'abc'},
      });
    });

    test('fromMap/toMap roundtrip for every status value', () {
      for (final status in NotificationStatus.values) {
        final raw = <String, dynamic>{
          'type': 'status',
          'status': status.value,
          'channel': null,
          'payload': null,
          'headers': <String, dynamic>{},
        };

        final event = NotificationEvent.fromMap(raw);
        expect(event.type, NotificationType.status);
        expect(event.status, status);
        expect(event.channel, isNull);
        expect(event.payload, isNull);
        expect(event.headers, isEmpty);
        expect(event.toMap(), raw);
      }
    });

    test('constructor defaults headers to an empty map', () {
      final event = NotificationEvent(type: NotificationType.status);
      expect(event.headers, isEmpty);
      expect(event.status, isNull);
      expect(event.channel, isNull);
      expect(event.payload, isNull);
    });

    test(
        'fromMap falls back to empty headers when headers is missing or not a map',
        () {
      expect(
        NotificationEvent.fromMap({'type': 'message', 'payload': 1}).headers,
        isEmpty,
      );
      expect(
        NotificationEvent.fromMap({'type': 'message', 'headers': 'bad'})
            .headers,
        isEmpty,
      );
      expect(
        NotificationEvent.fromMap({
          'type': 'message',
          'headers': [1, 2, 3],
        }).headers,
        isEmpty,
      );
    });

    test('fromMap ignores non-string channel values', () {
      expect(
        NotificationEvent.fromMap({'type': 'message', 'channel': 10}).channel,
        isNull,
      );
      expect(
        NotificationEvent.fromMap({'type': 'message', 'channel': 'ok'}).channel,
        'ok',
      );
    });

    test('fromMap throws FormatException for invalid or missing type', () {
      expect(
        () => NotificationEvent.fromMap({'type': 'unknown'}),
        throwsFormatException,
      );
      expect(
        () => NotificationEvent.fromMap({'status': 'connected'}),
        throwsFormatException,
      );
      expect(
        () => NotificationEvent.fromMap({'type': 1}),
        throwsFormatException,
      );
    });

    test('fromMap throws FormatException for invalid status', () {
      expect(
        () => NotificationEvent.fromMap({
          'type': 'status',
          'status': 'unknown',
        }),
        throwsFormatException,
      );
      expect(
        () => NotificationEvent.fromMap({'type': 'status', 'status': 42}),
        throwsFormatException,
      );
    });

    test('allChannel constant matches the server protocol', () {
      expect(allChannel, '*all*');
    });
  });

  group('ZapNotificationClient', () {
    late _TestNotificationServer server;
    final clients = <ZapNotificationClient>[];

    ZapNotificationClient createClient() {
      final client = ZapNotificationClient(server.url);
      clients.add(client);
      return client;
    }

    setUp(() async {
      server = await _TestNotificationServer.start();
    });

    tearDown(() async {
      for (final client in clients) {
        try {
          await client.disconnect();
        } catch (_) {}
      }
      clients.clear();
      await server.close();
    });

    test('subscribe and unsubscribe throw when not connected', () async {
      final client = createClient();

      await expectLater(client.subscribe('news'), throwsException);
      await expectLater(client.unsubscribe('news'), throwsException);
    });

    test('delivers status connected through a stream listened to after connect',
        () async {
      final client = createClient();

      await client.connect();
      expect(client.isConnected, isTrue);

      final iterator = StreamIterator<NotificationEvent>(client.notifications);
      expect(await iterator.moveNext(), isTrue);
      expect(iterator.current.type, NotificationType.status);
      expect(iterator.current.status, NotificationStatus.connected);
      expect(iterator.current.channel, isNull);
      await iterator.cancel();
    });

    test('notifications stream is single-subscription', () async {
      final client = createClient();

      expect(client.notifications.isBroadcast, isFalse);
      final subscription = client.notifications.listen((_) {});
      expect(
        () => client.notifications.listen((_) {}),
        throwsStateError,
      );
      await subscription.cancel();
    });

    test('callbacks receive status and message events', () async {
      final client = createClient();
      final events = <NotificationEvent>[];
      final connected = Completer<void>();
      final message = Completer<NotificationEvent>();

      client.onNotification((event) {
        events.add(event);
        if (event.type == NotificationType.status &&
            event.status == NotificationStatus.connected &&
            !connected.isCompleted) {
          connected.complete();
        }
        if (event.type == NotificationType.message && !message.isCompleted) {
          message.complete(event);
        }
      });

      await client.connect();
      await connected.future;

      final subscribed = server.nextControl('__zap_subscribe', channel: 'news');
      await client.subscribe('news');
      await subscribed;

      server.sendToChannel(
        'news',
        payload: {
          'title': 'hello',
        },
        headers: {'trace': 't-1'},
      );

      final event = await message.future;
      expect(event.type, NotificationType.message);
      expect(event.status, isNull);
      expect(event.channel, 'news');
      expect(event.payload, {
        'title': 'hello',
      });
      expect(event.headers, {'trace': 't-1'});
      expect(events.length, 2);
      expect(events.first.status, NotificationStatus.connected);
    });

    test('stream API receives connected status and messages', () async {
      final client = createClient();

      await client.connect();
      final iterator = StreamIterator<NotificationEvent>(client.notifications);
      expect(await iterator.moveNext(), isTrue);
      expect(iterator.current.status, NotificationStatus.connected);

      final subscribed =
          server.nextControl('__zap_subscribe', channel: 'alerts');
      await client.subscribe('alerts');
      await subscribed;

      server.sendToChannel(
        'alerts',
        payload: 'first',
        headers: {'k': 'v'},
      );

      expect(await iterator.moveNext(), isTrue);
      expect(iterator.current.type, NotificationType.message);
      expect(iterator.current.channel, 'alerts');
      expect(iterator.current.payload, 'first');
      expect(iterator.current.headers, {'k': 'v'});
      await iterator.cancel();
    });

    test('callbacks and stream receive the same events simultaneously',
        () async {
      final client = createClient();
      final callbackEvents = <NotificationEvent>[];
      client.onNotification(callbackEvents.add);

      await client.connect();

      final streamEvents = <NotificationEvent>[];
      final twoEvents = Completer<void>();
      final subscription = client.notifications.listen((event) {
        streamEvents.add(event);
        if (streamEvents.length == 2 && !twoEvents.isCompleted) {
          twoEvents.complete();
        }
      });

      final subscribed =
          server.nextControl('__zap_subscribe', channel: 'shared');
      await client.subscribe('shared');
      await subscribed;

      server.sendToChannel('shared', payload: 42, headers: {'h': 'v'});
      await twoEvents.future;

      expect(streamEvents.length, 2);
      expect(callbackEvents.length, 2);
      expect(streamEvents[0].type, NotificationType.status);
      expect(streamEvents[0].status, NotificationStatus.connected);
      expect(callbackEvents[0].type, NotificationType.status);
      expect(callbackEvents[0].status, NotificationStatus.connected);
      expect(streamEvents[1].type, NotificationType.message);
      expect(streamEvents[1].payload, 42);
      expect(callbackEvents[1].type, NotificationType.message);
      expect(callbackEvents[1].payload, 42);
      expect(callbackEvents[1].headers, {'h': 'v'});
      await subscription.cancel();
    });

    test('all-channel notifications reach every connected client', () async {
      final first = createClient();
      final second = createClient();

      final firstSocketFuture = server.nextConnection();
      await first.connect();
      await firstSocketFuture;
      final firstIterator =
          StreamIterator<NotificationEvent>(first.notifications);
      expect(await firstIterator.moveNext(), isTrue);
      expect(firstIterator.current.status, NotificationStatus.connected);

      final secondSocketFuture = server.nextConnection();
      await second.connect();
      await secondSocketFuture;
      final secondIterator =
          StreamIterator<NotificationEvent>(second.notifications);
      expect(await secondIterator.moveNext(), isTrue);
      expect(secondIterator.current.status, NotificationStatus.connected);

      server.sendToChannel(allChannel, payload: 'everyone');

      final firstNext = firstIterator.moveNext();
      final secondNext = secondIterator.moveNext();
      expect(await firstNext, isTrue);
      expect(await secondNext, isTrue);
      expect(firstIterator.current.type, NotificationType.message);
      expect(firstIterator.current.channel, allChannel);
      expect(firstIterator.current.payload, 'everyone');
      expect(secondIterator.current.type, NotificationType.message);
      expect(secondIterator.current.channel, allChannel);
      expect(secondIterator.current.payload, 'everyone');

      await firstIterator.cancel();
      await secondIterator.cancel();
    });

    test('routes concrete channels only to subscribed clients', () async {
      final first = createClient();
      final second = createClient();

      final firstSocketFuture = server.nextConnection();
      await first.connect();
      await firstSocketFuture;
      final firstIterator =
          StreamIterator<NotificationEvent>(first.notifications);
      expect(await firstIterator.moveNext(), isTrue);
      expect(firstIterator.current.status, NotificationStatus.connected);

      final secondSocketFuture = server.nextConnection();
      await second.connect();
      await secondSocketFuture;
      final secondIterator =
          StreamIterator<NotificationEvent>(second.notifications);
      expect(await secondIterator.moveNext(), isTrue);
      expect(secondIterator.current.status, NotificationStatus.connected);

      var firstSubscribed =
          server.nextControl('__zap_subscribe', channel: 'red');
      await first.subscribe('red');
      await firstSubscribed;

      var secondSubscribed =
          server.nextControl('__zap_subscribe', channel: 'blue');
      await second.subscribe('blue');
      await secondSubscribed;

      server.sendToChannel('red', payload: 'red-1');
      server.sendToChannel('blue', payload: 'blue-1');
      server.sendToChannel('red', payload: 'red-2');

      expect(await firstIterator.moveNext(), isTrue);
      expect(firstIterator.current.payload, 'red-1');
      expect(firstIterator.current.channel, 'red');
      expect(await firstIterator.moveNext(), isTrue);
      expect(firstIterator.current.payload, 'red-2');
      expect(firstIterator.current.channel, 'red');

      expect(await secondIterator.moveNext(), isTrue);
      expect(secondIterator.current.payload, 'blue-1');
      expect(secondIterator.current.channel, 'blue');

      await firstIterator.cancel();
      await secondIterator.cancel();
    });

    test('supports multiple channels, unknown channels and unsubscribe',
        () async {
      final client = createClient();

      await client.connect();
      final iterator = StreamIterator<NotificationEvent>(client.notifications);
      expect(await iterator.moveNext(), isTrue);
      expect(iterator.current.status, NotificationStatus.connected);

      var subscribed = server.nextControl('__zap_subscribe', channel: 'alpha');
      await client.subscribe('alpha');
      await subscribed;

      subscribed = server.nextControl('__zap_subscribe', channel: 'beta');
      await client.subscribe('beta');
      await subscribed;

      // No client is subscribed to gamma: it must not be delivered.
      server.sendToChannel('gamma', payload: 'ignored');
      server.sendToChannel('alpha', payload: 'alpha-1');
      expect(await iterator.moveNext(), isTrue);
      expect(iterator.current.channel, 'alpha');
      expect(iterator.current.payload, 'alpha-1');

      server.sendToChannel('beta', payload: 'beta-1');
      expect(await iterator.moveNext(), isTrue);
      expect(iterator.current.channel, 'beta');
      expect(iterator.current.payload, 'beta-1');

      final unsubscribed =
          server.nextControl('__zap_unsubscribe', channel: 'alpha');
      await client.unsubscribe('alpha');
      await unsubscribed;

      // alpha is no longer delivered; beta remains subscribed.
      server.sendToChannel('alpha', payload: 'alpha-after-unsubscribe');
      server.sendToChannel('beta', payload: 'beta-2');
      expect(await iterator.moveNext(), isTrue);
      expect(iterator.current.channel, 'beta');
      expect(iterator.current.payload, 'beta-2');
      await iterator.cancel();
    });

    test('ignores unrelated events and malformed notifications', () async {
      final client = createClient();
      final socketFuture = server.nextConnection();

      await client.connect();
      final socket = await socketFuture;
      final iterator = StreamIterator<NotificationEvent>(client.notifications);
      expect(await iterator.moveNext(), isTrue);
      expect(iterator.current.status, NotificationStatus.connected);

      server.sendRaw(
        socket,
        json.encode({
          'eventName': 'other',
          'payload': {'type': 'message', 'payload': 'ignored'},
        }),
      );
      server.sendRaw(socket, 'not json');
      server.sendRaw(
        socket,
        json.encode({
          'eventName': '__zap_notification',
          'payload': 'not-an-object',
        }),
      );
      server.sendRaw(
        socket,
        json.encode({
          'eventName': '__zap_notification',
          'payload': {'type': 'unknown'},
        }),
      );
      server.sendRaw(
        socket,
        json.encode({
          'eventName': '__zap_notification',
          'payload': {'type': 'status', 'status': 'bogus'},
        }),
      );
      server.sendRaw(
        socket,
        json.encode({
          'eventName': '__zap_notification',
          'payload': {
            'type': 'message',
            'status': null,
            'channel': 'raw',
            'payload': 'valid',
            'headers': {'n': 1},
          },
        }),
      );

      expect(await iterator.moveNext(), isTrue);
      expect(iterator.current.type, NotificationType.message);
      expect(iterator.current.channel, 'raw');
      expect(iterator.current.payload, 'valid');
      expect(iterator.current.headers, {'n': 1});
      await iterator.cancel();
    });

    test(
        'client.disconnect emits exactly one disconnected event and ends stream',
        () async {
      final client = createClient();
      final callbackEvents = <NotificationEvent>[];
      client.onNotification(callbackEvents.add);

      final connected = Completer<void>();
      final done = Completer<void>();
      final streamEvents = <NotificationEvent>[];
      client.notifications.listen(
        (event) {
          streamEvents.add(event);
          if (event.type == NotificationType.status &&
              event.status == NotificationStatus.connected &&
              !connected.isCompleted) {
            connected.complete();
          }
        },
        onDone: done.complete,
      );

      await client.connect();
      await connected.future;

      await client.disconnect();
      await done.future;

      // Calling disconnect again must not emit another disconnected event.
      await client.disconnect();

      expect(
        streamEvents
            .where((event) => event.status == NotificationStatus.disconnected)
            .length,
        1,
      );
      expect(
        callbackEvents
            .where((event) => event.status == NotificationStatus.disconnected)
            .length,
        1,
      );
      expect(streamEvents.length, 2);
      expect(callbackEvents.length, 2);
      expect(streamEvents.last.type, NotificationType.status);
      expect(streamEvents.last.status, NotificationStatus.disconnected);
      expect(callbackEvents.last.type, NotificationType.status);
      expect(callbackEvents.last.status, NotificationStatus.disconnected);
      expect(client.isConnected, isFalse);

      await expectLater(client.subscribe('news'), throwsException);
    });

    test('server close emits exactly one disconnected event and ends stream',
        () async {
      final client = createClient();
      final socketFuture = server.nextConnection();
      final callbackEvents = <NotificationEvent>[];
      client.onNotification(callbackEvents.add);

      final connected = Completer<void>();
      final done = Completer<void>();
      final streamEvents = <NotificationEvent>[];
      client.notifications.listen(
        (event) {
          streamEvents.add(event);
          if (event.type == NotificationType.status &&
              event.status == NotificationStatus.connected &&
              !connected.isCompleted) {
            connected.complete();
          }
        },
        onDone: done.complete,
      );

      await client.connect();
      final socket = await socketFuture;
      await connected.future;

      await socket.close();
      await done.future;

      expect(
        streamEvents
            .where((event) => event.status == NotificationStatus.disconnected)
            .length,
        1,
      );
      expect(
        callbackEvents
            .where((event) => event.status == NotificationStatus.disconnected)
            .length,
        1,
      );
      expect(streamEvents.length, 2);
      expect(callbackEvents.length, 2);
      expect(streamEvents.last.status, NotificationStatus.disconnected);
      expect(callbackEvents.last.status, NotificationStatus.disconnected);
      expect(client.isConnected, isFalse);
    });

    test('reconnect creates a fresh stream and keeps callbacks', () async {
      final client = createClient();
      final callbackEvents = <NotificationEvent>[];
      client.onNotification(callbackEvents.add);

      final firstStream = client.notifications;
      final firstConnected = Completer<void>();
      final firstDone = Completer<void>();
      firstStream.listen(
        (event) {
          if (event.type == NotificationType.status &&
              event.status == NotificationStatus.connected &&
              !firstConnected.isCompleted) {
            firstConnected.complete();
          }
        },
        onDone: firstDone.complete,
      );

      await client.connect();
      await firstConnected.future;
      await client.disconnect();
      await firstDone.future;

      expect(
        callbackEvents
            .where((event) => event.status == NotificationStatus.connected)
            .length,
        1,
      );
      expect(
        callbackEvents
            .where((event) => event.status == NotificationStatus.disconnected)
            .length,
        1,
      );

      await client.connect();
      final secondStream = client.notifications;
      expect(identical(firstStream, secondStream), isFalse);
      expect(secondStream.isBroadcast, isFalse);

      final iterator = StreamIterator<NotificationEvent>(secondStream);
      expect(await iterator.moveNext(), isTrue);
      expect(iterator.current.type, NotificationType.status);
      expect(iterator.current.status, NotificationStatus.connected);
      expect(
        callbackEvents
            .where((event) => event.status == NotificationStatus.connected)
            .length,
        2,
      );

      final subscribed =
          server.nextControl('__zap_subscribe', channel: 'again');
      await client.subscribe('again');
      await subscribed;

      server.sendToChannel('again', payload: 'after-reconnect');
      expect(await iterator.moveNext(), isTrue);
      expect(iterator.current.type, NotificationType.message);
      expect(iterator.current.payload, 'after-reconnect');
      expect(callbackEvents.last.type, NotificationType.message);
      expect(callbackEvents.last.payload, 'after-reconnect');
      expect(
        callbackEvents
            .where((event) => event.status == NotificationStatus.disconnected)
            .length,
        1,
      );
      await iterator.cancel();
    });

    test('connect throws an Exception when the server is unreachable',
        () async {
      final tempServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final port = tempServer.port;
      await tempServer.close(force: true);

      final client = ZapNotificationClient(
        Uri.parse('ws://127.0.0.1:$port/'),
      );
      await expectLater(client.connect(), throwsException);
    });
  });
}

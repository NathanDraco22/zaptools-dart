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
  final StreamController<void> _upgradeRequestsController =
      StreamController<void>.broadcast(sync: true);

  /// When set, websocket upgrades wait for this completer to complete before
  /// performing the handshake.
  Completer<void>? upgradeGate;

  /// Number of upcoming upgrade requests that should be rejected with a 503.
  int failNextUpgrades = 0;

  int _acceptedConnections = 0;
  int _upgradeRequests = 0;

  /// Number of websocket connections accepted over the server lifetime.
  int get acceptedConnections => _acceptedConnections;

  /// Number of websocket upgrade requests received.
  int get upgradeRequests => _upgradeRequests;

  Uri get url => Uri.parse('ws://127.0.0.1:${_server.port}/');

  /// Number of websocket clients currently connected to the test server.
  int get connectedClientCount => _clients.length;

  /// Completes with the next client socket accepted by the server.
  Future<WebSocket> nextConnection() => _connectionsController.stream.first;

  /// Completes when the server receives the next websocket upgrade request.
  Future<void> nextUpgradeRequest() => _upgradeRequestsController.stream.first;

  /// Completes with the next subscribe/unsubscribe control message matching
  /// [eventName] and optionally [channel].
  /// Completes with the next incoming message (control or normal event)
  /// matching [eventName].
  Future<Map<String, dynamic>> nextEvent(String eventName) {
    return _controlsController.stream
        .firstWhere((event) => event['eventName'] == eventName);
  }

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

    if (!_upgradeRequestsController.isClosed) {
      _upgradeRequestsController.add(null);
    }
    _upgradeRequests++;
    final gate = upgradeGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }

    if (failNextUpgrades > 0) {
      failNextUpgrades--;
      try {
        request.response.statusCode = HttpStatus.serviceUnavailable;
        await request.response.close();
      } catch (_) {}
      return;
    }

    final WebSocket socket;
    try {
      socket = await WebSocketTransformer.upgrade(request);
    } catch (_) {
      return;
    }

    _acceptedConnections++;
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
        if (!_controlsController.isClosed) {
          _controlsController.add(control);
        }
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
    if (!_connectionsController.isClosed) {
      _connectionsController.add(socket);
    }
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
    final gate = upgradeGate;
    if (gate != null && !gate.isCompleted) {
      gate.complete();
    }
    for (final socket in List<WebSocket>.of(_clients)) {
      try {
        await socket.close();
      } catch (_) {}
    }
    _clients.clear();
    _subscriptions.clear();
    await _connectionsController.close();
    await _controlsController.close();
    await _upgradeRequestsController.close();
    await _server.close(force: true);
  }
}

Future<void> _waitFor(
  bool Function() condition, {
  String? reason,
  Duration timeout = const Duration(seconds: 2),
}) async {
  final stopwatch = Stopwatch()..start();
  while (!condition()) {
    if (stopwatch.elapsed > timeout) {
      throw TimeoutException('Timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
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

    test('sendEvent throws an Exception when not connected', () async {
      final client = createClient();

      await expectLater(
        client.sendEvent('chat', {'text': 'hola'}),
        throwsA(
          isA<Exception>().having(
            (error) => error.toString(),
            'message',
            contains('ZapNotificationClient is not connected to the server'),
          ),
        ),
      );
      await expectLater(
        client.sendEvent('chat', {'text': 'hola'}, headers: {'trace': '1'}),
        throwsException,
      );
    });

    test('sendEvent sends eventName, payload and headers to the server',
        () async {
      final client = createClient();
      await client.connect();

      final eventFuture = server.nextEvent('chat');
      await client.sendEvent(
        'chat',
        {'text': 'hola'},
        headers: {'trace': '1'},
      );

      final event = await eventFuture.timeout(const Duration(seconds: 2));
      expect(event, {
        'eventName': 'chat',
        'payload': {'text': 'hola'},
        'headers': {'trace': '1'},
      });
    });

    test('sendEvent omits headers when not provided', () async {
      final client = createClient();
      await client.connect();

      final eventFuture = server.nextEvent('ping');
      await client.sendEvent('ping', 'pong');

      final event = await eventFuture.timeout(const Duration(seconds: 2));
      expect(event, {
        'eventName': 'ping',
        'payload': 'pong',
      });
      expect(event.containsKey('headers'), isFalse);
    });

    test('sendEvent throws after disconnect', () async {
      final client = createClient();
      await client.connect();
      await client.disconnect();

      await expectLater(
        client.sendEvent('chat', {'text': 'hola'}),
        throwsException,
      );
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

    test(
        'auto reconnect reconnects, keeps callbacks and restores subscriptions',
        () async {
      final client = createClient();
      final events = <NotificationEvent>[];
      client.onNotification(events.add);

      final firstSocketFuture = server.nextConnection();
      await client.connect();
      final firstSocket = await firstSocketFuture;

      final firstStream = client.notifications;
      final firstIterator = StreamIterator<NotificationEvent>(firstStream);
      expect(await firstIterator.moveNext(), isTrue);
      expect(firstIterator.current.status, NotificationStatus.connected);

      final subscribed = server.nextControl('__zap_subscribe', channel: 'news');
      await client.subscribe('news');
      await subscribed;

      client.enableAutoReconnect(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 20),
          maxDelay: Duration(milliseconds: 50),
          backoffFactor: 2,
        ),
      );
      expect(client.isAutoReconnectEnabled, isTrue);

      final secondSocketFuture = server.nextConnection();
      final resubscribed =
          server.nextControl('__zap_subscribe', channel: 'news');

      await firstSocket.close();

      final secondSocket =
          await secondSocketFuture.timeout(const Duration(seconds: 2));
      expect(secondSocket, isNot(same(firstSocket)));
      await resubscribed.timeout(const Duration(seconds: 2));

      await _waitFor(
        () =>
            events
                .where((event) =>
                    event.type == NotificationType.status &&
                    event.status == NotificationStatus.connected)
                .length >=
            2,
        reason: 'second connected notification',
      );
      expect(client.isConnected, isTrue);

      final secondStream = client.notifications;
      expect(identical(firstStream, secondStream), isFalse);
      final secondIterator = StreamIterator<NotificationEvent>(secondStream);
      expect(await secondIterator.moveNext(), isTrue);
      expect(secondIterator.current.status, NotificationStatus.connected);

      server.sendToChannel('news', payload: 'after-reconnect');
      expect(await secondIterator.moveNext(), isTrue);
      expect(secondIterator.current.type, NotificationType.message);
      expect(secondIterator.current.channel, 'news');
      expect(secondIterator.current.payload, 'after-reconnect');
      expect(events.last.type, NotificationType.message);
      expect(events.last.payload, 'after-reconnect');

      // The previous stream received disconnected and then closed.
      expect(await firstIterator.moveNext(), isTrue);
      expect(firstIterator.current.status, NotificationStatus.disconnected);
      expect(await firstIterator.moveNext(), isFalse);
      await secondIterator.cancel();
    });

    test(
        'tryReConnect absorbs auto reconnect during its delay and opens one session',
        () async {
      final client = createClient();
      final events = <NotificationEvent>[];
      client.onNotification(events.add);

      final firstSocketFuture = server.nextConnection();
      await client.connect();
      final firstSocket = await firstSocketFuture;
      await _waitFor(
        () => client.isConnected,
        reason: 'initial connection',
      );

      final subscribed =
          server.nextControl('__zap_subscribe', channel: 'orders');
      await client.subscribe('orders');
      await subscribed;

      client.enableAutoReconnect(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 20),
          maxDelay: Duration(milliseconds: 50),
          backoffFactor: 2,
        ),
      );

      final firstStream = client.notifications;
      final secondSocketFuture = server.nextConnection();
      final resubscribed =
          server.nextControl('__zap_subscribe', channel: 'orders');

      final manual = client.tryReConnect(const Duration(milliseconds: 200));
      await Future<void>.delayed(const Duration(milliseconds: 40));
      await firstSocket.close();

      await manual.timeout(const Duration(seconds: 2));
      final secondSocket =
          await secondSocketFuture.timeout(const Duration(seconds: 2));
      expect(secondSocket, isNot(same(firstSocket)));
      await resubscribed.timeout(const Duration(seconds: 2));

      await _waitFor(
        () =>
            client.isConnected &&
            events
                    .where((event) =>
                        event.type == NotificationType.status &&
                        event.status == NotificationStatus.connected)
                    .length ==
                2,
        reason: 'single manual reconnection',
      );
      // Wait past the automatic delay to catch any duplicated attempt.
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(client.isConnected, isTrue);
      expect(server.acceptedConnections, 2);
      expect(server.connectedClientCount, 1);

      final connectedIndices = <int>[
        for (var i = 0; i < events.length; i++)
          if (events[i].type == NotificationType.status &&
              events[i].status == NotificationStatus.connected)
            i,
      ];
      final disconnectedIndices = <int>[
        for (var i = 0; i < events.length; i++)
          if (events[i].type == NotificationType.status &&
              events[i].status == NotificationStatus.disconnected)
            i,
      ];
      expect(connectedIndices, hasLength(2));
      expect(disconnectedIndices, hasLength(1));
      expect(disconnectedIndices.single, lessThan(connectedIndices.last));

      final secondStream = client.notifications;
      expect(identical(firstStream, secondStream), isFalse);
      final iterator = StreamIterator<NotificationEvent>(secondStream);
      expect(await iterator.moveNext(), isTrue);
      expect(iterator.current.type, NotificationType.status);
      expect(iterator.current.status, NotificationStatus.connected);

      server.sendToChannel('orders', payload: 'after-manual-reconnect');
      expect(await iterator.moveNext(), isTrue);
      expect(iterator.current.type, NotificationType.message);
      expect(iterator.current.channel, 'orders');
      expect(iterator.current.payload, 'after-manual-reconnect');
      expect(events.last.type, NotificationType.message);
      expect(events.last.payload, 'after-manual-reconnect');
      await iterator.cancel();
    });

    test('tryReConnect while connected keeps the live session', () async {
      final client = createClient();
      final events = <NotificationEvent>[];
      client.onNotification(events.add);

      final firstSocketFuture = server.nextConnection();
      await client.connect();
      final firstSocket = await firstSocketFuture;
      await _waitFor(
        () => client.isConnected,
        reason: 'initial connection',
      );
      final firstStream = client.notifications;

      await client.tryReConnect(const Duration(milliseconds: 20));
      await Future<void>.delayed(const Duration(milliseconds: 40));

      expect(client.isConnected, isTrue);
      expect(server.acceptedConnections, 1);
      expect(server.connectedClientCount, 1);
      expect(
        events.where((event) =>
            event.type == NotificationType.status &&
            event.status == NotificationStatus.disconnected),
        isEmpty,
      );
      expect(
        events.where((event) =>
            event.type == NotificationType.status &&
            event.status == NotificationStatus.connected),
        hasLength(1),
      );

      // The original stream is still open and buffered the initial status.
      final iterator = StreamIterator<NotificationEvent>(firstStream);
      expect(await iterator.moveNext(), isTrue);
      expect(iterator.current.status, NotificationStatus.connected);
      server.sendToChannel(allChannel, payload: 'still-live');
      expect(await iterator.moveNext(), isTrue);
      expect(iterator.current.type, NotificationType.message);
      expect(iterator.current.channel, allChannel);
      expect(iterator.current.payload, 'still-live');
      await iterator.cancel();
      expect(firstSocket, isNotNull);
    });

    test('disconnect cancels pending auto reconnect', () async {
      final client = createClient();
      final firstSocketFuture = server.nextConnection();
      await client.connect();
      final firstSocket = await firstSocketFuture;
      await _waitFor(() => client.isConnected, reason: 'initial connection');

      client.enableAutoReconnect(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 50),
          maxDelay: Duration(milliseconds: 50),
        ),
      );

      // Drop from the server: a reconnect attempt gets scheduled.
      await firstSocket.close();
      await client.disconnect();
      await Future<void>.delayed(const Duration(milliseconds: 180));

      expect(server.connectedClientCount, 0);
      expect(client.isConnected, isFalse);
    });

    test('manual disconnect does not trigger auto reconnect', () async {
      final client = createClient();
      await client.connect();

      client.enableAutoReconnect(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 20),
          maxDelay: Duration(milliseconds: 40),
        ),
      );

      await client.disconnect();
      await Future<void>.delayed(const Duration(milliseconds: 150));

      expect(server.connectedClientCount, 0);
      expect(client.isConnected, isFalse);
    });

    test('disableAutoReconnect stops reconnection', () async {
      final client = createClient();
      final firstSocketFuture = server.nextConnection();
      await client.connect();
      final firstSocket = await firstSocketFuture;

      client.enableAutoReconnect(
        policy: const ReconnectPolicy(initialDelay: Duration(milliseconds: 10)),
      );
      client.disableAutoReconnect();
      expect(client.isAutoReconnectEnabled, isFalse);

      await firstSocket.close();
      await Future<void>.delayed(const Duration(milliseconds: 120));

      expect(server.connectedClientCount, 0);
      expect(client.isConnected, isFalse);
    });

    test('tryReConnect reconnects and restores subscriptions', () async {
      final client = createClient();
      final events = <NotificationEvent>[];
      client.onNotification(events.add);
      final firstSocketFuture = server.nextConnection();
      await client.connect();
      final firstSocket = await firstSocketFuture;

      final subscribed =
          server.nextControl('__zap_subscribe', channel: 'orders');
      await client.subscribe('orders');
      await subscribed;

      await firstSocket.close();
      await _waitFor(
        () => events.any((event) =>
            event.type == NotificationType.status &&
            event.status == NotificationStatus.disconnected),
        reason: 'disconnected after server close',
      );
      expect(client.isConnected, isFalse);

      final secondSocketFuture = server.nextConnection();
      final resubscribed =
          server.nextControl('__zap_subscribe', channel: 'orders');

      await client.tryReConnect(const Duration(milliseconds: 10));
      await secondSocketFuture.timeout(const Duration(seconds: 2));
      await resubscribed.timeout(const Duration(seconds: 2));

      await _waitFor(
        () => client.isConnected,
        reason: 'connected after tryReConnect',
      );
      await _waitFor(
        () =>
            events
                .where((event) =>
                    event.type == NotificationType.status &&
                    event.status == NotificationStatus.connected)
                .length >=
            2,
        reason: 'connected notification after tryReConnect',
      );

      final iterator = StreamIterator<NotificationEvent>(client.notifications);
      expect(await iterator.moveNext(), isTrue);
      expect(iterator.current.status, NotificationStatus.connected);

      server.sendToChannel('orders', payload: 'manual-reconnect');
      expect(await iterator.moveNext(), isTrue);
      expect(iterator.current.channel, 'orders');
      expect(iterator.current.payload, 'manual-reconnect');
      await iterator.cancel();
    });

    test('disconnect cancels an in-flight automatic reconnect attempt',
        () async {
      final client = createClient();
      final events = <NotificationEvent>[];
      client.onNotification(events.add);

      final firstSocketFuture = server.nextConnection();
      await client.connect();
      final firstSocket = await firstSocketFuture;
      await _waitFor(() => client.isConnected, reason: 'initial connection');

      client.enableAutoReconnect(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 20),
          maxDelay: Duration(milliseconds: 20),
        ),
      );

      final gate = Completer<void>();
      server.upgradeGate = gate;
      final upgradeRequested = server.nextUpgradeRequest();

      await firstSocket.close();
      await upgradeRequested.timeout(const Duration(seconds: 2));

      // The automatic attempt is now waiting for the websocket handshake.
      await client.disconnect();
      gate.complete();
      server.upgradeGate = null;

      await _waitFor(
        () => server.connectedClientCount == 0,
        reason: 'discarded handshake socket cleanup',
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));

      expect(client.isConnected, isFalse);
      expect(server.connectedClientCount, 0);
      expect(
        events
            .where((event) =>
                event.type == NotificationType.status &&
                event.status == NotificationStatus.connected)
            .length,
        1,
      );
      expect(
        events
            .where((event) =>
                event.type == NotificationType.status &&
                event.status == NotificationStatus.disconnected)
            .length,
        1,
      );
    });

    test('tryReConnect cancels a pending automatic reconnect timer', () async {
      final client = createClient();
      final events = <NotificationEvent>[];
      client.onNotification(events.add);

      final firstSocketFuture = server.nextConnection();
      await client.connect();
      final firstSocket = await firstSocketFuture;
      await _waitFor(() => client.isConnected, reason: 'initial connection');

      client.enableAutoReconnect(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 400),
          maxDelay: Duration(milliseconds: 400),
        ),
      );

      final disconnected = Completer<void>();
      client.onNotification((event) {
        if (event.type == NotificationType.status &&
            event.status == NotificationStatus.disconnected &&
            !disconnected.isCompleted) {
          disconnected.complete();
        }
      });

      final secondConnection = server.nextConnection();
      await firstSocket.close();
      await disconnected.future.timeout(const Duration(seconds: 2));

      await client.tryReConnect(const Duration(milliseconds: 10));
      final secondSocket =
          await secondConnection.timeout(const Duration(seconds: 2));
      expect(secondSocket, isNot(same(firstSocket)));
      await _waitFor(() => client.isConnected, reason: 'manual reconnect');

      // Wait past the original automatic timer to ensure it was cancelled and
      // no second socket is opened.
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(server.connectedClientCount, 1);
      expect(server.acceptedConnections, 2);
      expect(client.isConnected, isTrue);
    });

    test('disableAutoReconnect cancels an in-flight reconnect attempt',
        () async {
      final client = createClient();
      final firstSocketFuture = server.nextConnection();
      await client.connect();
      final firstSocket = await firstSocketFuture;
      await _waitFor(() => client.isConnected, reason: 'initial connection');

      client.enableAutoReconnect(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 20),
          maxDelay: Duration(milliseconds: 20),
        ),
      );

      final gate = Completer<void>();
      server.upgradeGate = gate;
      final upgradeRequested = server.nextUpgradeRequest();
      await firstSocket.close();
      await upgradeRequested.timeout(const Duration(seconds: 2));

      client.disableAutoReconnect();
      expect(client.isAutoReconnectEnabled, isFalse);
      gate.complete();
      server.upgradeGate = null;

      await _waitFor(
        () => server.connectedClientCount == 0,
        reason: 'discarded handshake socket cleanup',
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));

      expect(client.isConnected, isFalse);
      expect(server.connectedClientCount, 0);
    });

    test('failed tryReConnect resumes automatic reconnect when enabled',
        () async {
      final client = createClient();
      final connected = Completer<void>();
      client.onNotification((event) {
        if (event.type == NotificationType.status &&
            event.status == NotificationStatus.connected &&
            !connected.isCompleted) {
          connected.complete();
        }
      });

      client.enableAutoReconnect(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 20),
          maxDelay: Duration(milliseconds: 20),
          maxAttempts: 3,
        ),
      );
      server.failNextUpgrades = 1;

      final retryConnection = server.nextConnection();
      await client.tryReConnect(const Duration(milliseconds: 5));
      expect(client.isConnected, isFalse);
      expect(server.upgradeRequests, 1);

      await retryConnection.timeout(const Duration(seconds: 2));
      await _waitFor(
        () => client.isConnected && connected.isCompleted,
        reason: 'automatic retry after failed manual attempt',
      );
      expect(server.upgradeRequests, 2);
    });

    test('failed connect during an in-flight automatic attempt resumes retries',
        () async {
      final client = createClient();
      var connectedCount = 0;
      client.onNotification((event) {
        if (event.type == NotificationType.status &&
            event.status == NotificationStatus.connected) {
          connectedCount++;
        }
      });

      final firstConnection = server.nextConnection();
      await client.connect();
      final firstSocket = await firstConnection;
      await _waitFor(
        () => client.isConnected && connectedCount == 1,
        reason: 'initial connection',
      );

      client.enableAutoReconnect(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 5),
          maxDelay: Duration(milliseconds: 5),
        ),
      );

      final gate = Completer<void>();
      server.upgradeGate = gate;
      final autoAttemptStarted = server.nextUpgradeRequest();
      await firstSocket.close();
      await autoAttemptStarted.timeout(const Duration(seconds: 2));

      final manualAttemptStarted = server.nextUpgradeRequest();
      final connectFuture = client.connect();
      final connectExpectation = expectLater(connectFuture, throwsException);
      await manualAttemptStarted.timeout(const Duration(seconds: 2));

      server.failNextUpgrades = 2;
      final retryConnection = server.nextConnection();
      gate.complete();
      server.upgradeGate = null;

      await connectExpectation.timeout(const Duration(seconds: 2));
      await retryConnection.timeout(const Duration(seconds: 2));
      await _waitFor(
        () => client.isConnected && connectedCount >= 2,
        reason: 'automatic retry after failed manual connect',
      );
      expect(server.upgradeRequests, 4);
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

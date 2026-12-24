import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zaptools_server/src/server/tools/id_controller.dart';
import 'package:zaptools_server/zaptools_server.dart';

class TestClient {
  TestClient(this.webSocket) : _iterator = StreamIterator<dynamic>(webSocket);

  final WebSocket webSocket;
  final StreamIterator<dynamic> _iterator;

  static Future<TestClient> connect(String url, {String? id}) async {
    final socket = await WebSocket.connect(
      id == null ? url : '$url?id=${Uri.encodeQueryComponent(id)}',
    );
    return TestClient(socket);
  }

  Future<Map<String, dynamic>> nextEvent() async {
    final hasNext =
        await _iterator.moveNext().timeout(const Duration(seconds: 5));
    if (!hasNext) {
      throw StateError('WebSocket closed before receiving an event');
    }
    final raw = _iterator.current;
    return jsonDecode(raw as String) as Map<String, dynamic>;
  }

  void send(String eventName, dynamic payload) {
    webSocket.add(jsonEncode({'eventName': eventName, 'payload': payload}));
  }

  Future<void> close() => webSocket.close();
}

Future<void> expectNextStatus(
  TestClient client,
  String status, {
  dynamic payload,
}) async {
  final event = await client.nextEvent();
  expect(event, {
    'eventName': notificationEvent,
    'payload': {
      'type': 'status',
      'status': status,
      'channel': null,
      'payload': payload,
      'headers': <String, dynamic>{},
    },
    'headers': <String, dynamic>{},
  });
}

Future<void> expectNextMessage(
  TestClient client, {
  required String? channel,
  required dynamic payload,
  Map<String, dynamic>? headers,
}) async {
  final event = await client.nextEvent();
  expect(event, {
    'eventName': notificationEvent,
    'payload': {
      'type': 'message',
      'status': null,
      'channel': channel,
      'payload': payload,
      'headers': headers ?? <String, dynamic>{},
    },
    'headers': <String, dynamic>{},
  });
}

Future<void> waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 2),
}) async {
  final stopwatch = Stopwatch()..start();
  while (!condition()) {
    if (stopwatch.elapsed > timeout) {
      fail('Timed out waiting for condition');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

class RecordingIdStrategy extends ZapIdStrategy {
  String? receivedId;
  int calls = 0;

  @override
  String eval([String? id]) {
    calls++;
    receivedId = id;
    return id ?? 'generated-$calls';
  }
}

void main() {
  group('ZapServer notifications e2e', () {
    late NotificationChannel channel;
    late ZapServer app;
    late HttpServer server;
    late String url;
    final clients = <TestClient>[];
    final connectedIds = <String>[];
    final connectedWaiters = <String, Completer<void>>{};
    final disconnectedWaiters = <String, Completer<void>>{};
    Completer<void>? pingCompleter;

    setUp(() async {
      channel = NotificationChannel();
      clients.clear();
      connectedIds.clear();
      connectedWaiters.clear();
      disconnectedWaiters.clear();
      pingCompleter = null;

      app = ZapServer(
        address: '127.0.0.1',
        port: 0,
        path: '/notifications',
        shared: false,
        notificationChannel: channel,
      );

      app.onConnected((context) {
        connectedIds.add(context.connection.id);
        final waiter = connectedWaiters.remove(context.connection.id);
        if (waiter != null && !waiter.isCompleted) waiter.complete();
      });
      app.onDisconnected((context) {
        final waiter = disconnectedWaiters.remove(context.connection.id);
        if (waiter != null && !waiter.isCompleted) waiter.complete();
      });
      app.onEvent('__test_ping', (context) {
        final completer = pingCompleter;
        if (completer != null && !completer.isCompleted) {
          completer.complete();
        }
      });
      app.onEvent('explode', (context) {
        throw StateError('handler exploded');
      });

      server = await app.start();
      url = 'ws://127.0.0.1:${server.port}/notifications';
    });

    tearDown(() async {
      for (final client in clients) {
        await client.close();
      }
      await server.close(force: true);
    });

    Future<TestClient> connectClient({String? id}) async {
      Completer<void>? connected;
      if (id != null) {
        connected = Completer<void>();
        connectedWaiters[id] = connected;
      }

      final client = await TestClient.connect(url, id: id);
      clients.add(client);
      await expectNextStatus(client, 'connected');

      if (id != null) {
        await connected!.future.timeout(const Duration(seconds: 2));
        connectedWaiters.remove(id);
      }
      return client;
    }

    Future<void> sync(TestClient client) async {
      final completer = Completer<void>();
      pingCompleter = completer;
      client.send('__test_ping', null);
      await completer.future.timeout(const Duration(seconds: 2));
      pingCompleter = null;
    }

    Future<void> subscribe(TestClient client, dynamic payload) async {
      client.send(subscribeEvent, payload);
      await sync(client);
    }

    Future<void> unsubscribe(TestClient client, dynamic payload) async {
      client.send(unsubscribeEvent, payload);
      await sync(client);
    }

    test(
        'sends connected status and broadcasts all/empty/null/whitespace channels',
        () async {
      final client = await connectClient();
      expect(connectedIds, hasLength(1));
      expect(channel.connectionsCount, 1);

      expect(channel.notify('*all*', 'hello', headers: {'x': '1'}), 1);
      await expectNextMessage(
        client,
        channel: '*all*',
        payload: 'hello',
        headers: {'x': '1'},
      );

      expect(channel.notify('', 'empty'), 1);
      await expectNextMessage(client, channel: '*all*', payload: 'empty');

      expect(channel.notify(null, 'null-channel'), 1);
      await expectNextMessage(client,
          channel: '*all*', payload: 'null-channel');

      expect(channel.notify('   ', 'spaces'), 1);
      await expectNextMessage(client, channel: '*all*', payload: 'spaces');

      expect(channel.notify('unknown', 'nobody'), 0);
      expect(channel.channels, isNot(contains('unknown')));
    });

    test('handles dynamic subscriptions, multiple channels and unsubscribe',
        () async {
      final client = await connectClient(id: 'client-1');
      expect(connectedIds, contains('client-1'));

      await subscribe(client, {'channel': 'news'});
      await subscribe(client, 'sports');
      expect(channel.channels, {'news', 'sports'});
      expect(channel.connectionsCount, 1);

      expect(channel.notify('unknown', 'x'), 0);
      expect(
        channel.notify(
          'news',
          {'title': 'Hello'},
          headers: {'priority': 'high'},
        ),
        1,
      );
      await expectNextMessage(
        client,
        channel: 'news',
        payload: {'title': 'Hello'},
        headers: {'priority': 'high'},
      );

      expect(channel.notify('sports', 'goal'), 1);
      await expectNextMessage(client, channel: 'sports', payload: 'goal');

      await unsubscribe(client, {'channel': '  news  '});
      expect(channel.channels, {'sports'});
      expect(channel.notify('news', 'gone'), 0);

      await subscribe(client, {'channel': '*all*'});
      await subscribe(client, '');
      expect(channel.channels, {'sports'});
      expect(channel.notify('sports', 'still here'), 1);
      await expectNextMessage(
        client,
        channel: 'sports',
        payload: 'still here',
      );

      await unsubscribe(client, '*all*');
      expect(channel.channels, {'sports'});
      expect(channel.notify('sports', 'after noop unsubscribe'), 1);
      await expectNextMessage(
        client,
        channel: 'sports',
        payload: 'after noop unsubscribe',
      );

      await unsubscribe(client, 'sports');
      expect(channel.channels, isEmpty);
      expect(channel.notify('sports', 'gone'), 0);

      expect(channel.notify('*all*', 'all'), 1);
      await expectNextMessage(client, channel: '*all*', payload: 'all');

      final disconnected = Completer<void>();
      disconnectedWaiters['client-1'] = disconnected;
      await client.close();
      await disconnected.future.timeout(const Duration(seconds: 2));
      expect(channel.connectionsCount, 0);
      expect(channel.channels, isEmpty);
      expect(channel.notify('*all*', 'nobody'), 0);
    });

    test('targets subscribed clients and broadcasts to all registered clients',
        () async {
      final c1 = await connectClient(id: 'c1');
      final c2 = await connectClient(id: 'c2');
      expect(channel.connectionsCount, 2);

      await subscribe(c1, {'channel': 'news'});
      await subscribe(c2, 'sports');

      expect(channel.notify('news', 'news-1'), 1);
      await expectNextMessage(c1, channel: 'news', payload: 'news-1');

      expect(channel.notify('sports', 'sports-1'), 1);
      await expectNextMessage(c2, channel: 'sports', payload: 'sports-1');

      expect(channel.notify('*all*', 'all-1'), 2);
      await expectNextMessage(c1, channel: '*all*', payload: 'all-1');
      await expectNextMessage(c2, channel: '*all*', payload: 'all-1');

      expect(channel.notify('', 'all-2'), 2);
      await expectNextMessage(c1, channel: '*all*', payload: 'all-2');
      await expectNextMessage(c2, channel: '*all*', payload: 'all-2');

      await subscribe(c2, {'channel': 'news'});
      expect(channel.notify('news', 'news-2'), 2);
      await expectNextMessage(c1, channel: 'news', payload: 'news-2');
      await expectNextMessage(c2, channel: 'news', payload: 'news-2');

      await unsubscribe(c1, {'channel': 'news'});
      expect(channel.notify('news', 'news-3'), 1);
      await expectNextMessage(c2, channel: 'news', payload: 'news-3');

      final disconnected = Completer<void>();
      disconnectedWaiters['c2'] = disconnected;
      await c2.close();
      await disconnected.future.timeout(const Duration(seconds: 2));
      expect(channel.connectionsCount, 1);
      expect(channel.channels, isEmpty);
      expect(channel.notify('news', 'gone'), 0);
      expect(channel.notify('sports', 'gone'), 0);

      expect(channel.notify('*all*', 'all-3'), 1);
      await expectNextMessage(c1, channel: '*all*', payload: 'all-3');
    });

    test('sends error status when an application handler throws', () async {
      final client = await connectClient();

      client.send('explode', {'detail': 'x'});
      final event = await client.nextEvent();
      expect(event['eventName'], notificationEvent);
      final payload = event['payload'] as Map<String, dynamic>;
      expect(payload['type'], 'status');
      expect(payload['status'], 'error');
      expect(payload['channel'], isNull);
      expect(payload['headers'], <String, dynamic>{});
      expect(payload['payload'], contains('explode'));
      expect(payload['payload'], contains('handler exploded'));

      expect(channel.notify('*all*', 'still alive'), 1);
      await expectNextMessage(client, channel: '*all*', payload: 'still alive');
    });

    test('ignores invalid data and hides subscription events from app handlers',
        () async {
      var appSubscribeCalls = 0;
      app.onEvent(subscribeEvent, (context) {
        appSubscribeCalls++;
      });
      final client = await connectClient();

      client.webSocket.add('not-json');
      await subscribe(client, {'channel': 'news'});

      expect(appSubscribeCalls, 0);
      expect(channel.channels, {'news'});
      expect(channel.notify('news', 'ok'), 1);
      await expectNextMessage(client, channel: 'news', payload: 'ok');
    });
  });

  group('IONotificationConnector e2e', () {
    late NotificationChannel channel;
    late HttpServer server;
    late String url;
    String? connectorConnectionId;
    final clients = <TestClient>[];
    final connectors = <IONotificationConnector>[];
    final strategies = <RecordingIdStrategy>[];

    setUp(() async {
      channel = NotificationChannel();
      connectorConnectionId = null;
      clients.clear();
      connectors.clear();
      strategies.clear();

      server = await HttpServer.bind('127.0.0.1', 0);
      server.listen((request) async {
        if (request.uri.path == '/notifications' &&
            WebSocketTransformer.isUpgradeRequest(request)) {
          final strategy = RecordingIdStrategy();
          strategies.add(strategy);
          final connector = IONotificationConnector(
            request,
            channel,
            connectionId: connectorConnectionId,
            idStrategy: strategy,
          );
          connectors.add(connector);
          connector.start();
          return;
        }
        request.response.statusCode = 404;
        await request.response.close();
      });
      url = 'ws://127.0.0.1:${server.port}/notifications';
    });

    tearDown(() async {
      for (final client in clients) {
        await client.close();
      }
      for (final connector in connectors) {
        connector.close();
      }
      await server.close(force: true);
    });

    Future<void> barrier(TestClient client) async {
      // The channel's internal "connected" handler replies with a connected
      // status, which acts as a deterministic ordering barrier.
      client.send('connected', {});
      await expectNextStatus(client, 'connected');
    }

    test('handles connected status, subscriptions, messages and cleanup',
        () async {
      final client = await TestClient.connect(url, id: 'conn-1');
      clients.add(client);
      await expectNextStatus(client, 'connected');

      expect(strategies, hasLength(1));
      expect(strategies.single.receivedId, 'conn-1');
      expect(channel.connectionsCount, 1);

      expect(channel.notify('*all*', 'hello'), 1);
      await expectNextMessage(client, channel: '*all*', payload: 'hello');

      client.send(subscribeEvent, {'channel': 'alerts'});
      await barrier(client);
      expect(channel.channels, {'alerts'});
      expect(
        channel.notify(
          'alerts',
          {'level': 'warn'},
          headers: {'source': 'test'},
        ),
        1,
      );
      await expectNextMessage(
        client,
        channel: 'alerts',
        payload: {'level': 'warn'},
        headers: {'source': 'test'},
      );

      client.send(subscribeEvent, 'ops');
      await barrier(client);
      expect(channel.channels, {'alerts', 'ops'});
      expect(channel.notify('ops', 'deploy'), 1);
      await expectNextMessage(client, channel: 'ops', payload: 'deploy');

      client.send(unsubscribeEvent, {'channel': ' alerts '});
      await barrier(client);
      expect(channel.channels, {'ops'});
      expect(channel.notify('alerts', 'gone'), 0);

      expect(channel.notify('*all*', 'broadcast'), 1);
      await expectNextMessage(client, channel: '*all*', payload: 'broadcast');

      client.webSocket.add('not-json');
      await barrier(client);
      expect(channel.channels, {'ops'});

      await client.close();
      await waitFor(() => channel.connectionsCount == 0);
      expect(channel.channels, isEmpty);
      expect(channel.notify('*all*', 'nobody'), 0);
    });

    test('connectionId overrides query id and close removes the connection',
        () async {
      connectorConnectionId = 'fixed-id';
      final client = await TestClient.connect(url, id: 'query-id');
      clients.add(client);
      await expectNextStatus(client, 'connected');

      expect(strategies.single.receivedId, 'fixed-id');
      expect(channel.connectionsCount, 1);

      connectors.single.close();
      expect(channel.connectionsCount, 0);
      expect(channel.notify('*all*', 'after-close'), 0);
    });

    test('generates an id when neither connectionId nor query id is provided',
        () async {
      final client = await TestClient.connect(url);
      clients.add(client);
      await expectNextStatus(client, 'connected');

      expect(strategies.single.receivedId, isNull);
      expect(channel.connectionsCount, 1);
    });
  });
}

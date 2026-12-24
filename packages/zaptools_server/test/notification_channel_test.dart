import 'package:test/test.dart';
import 'package:zaptools_server/src/server/adapter/adapter_interface.dart';
import 'package:zaptools_server/src/server/tools/event_processor.dart';
import 'package:zaptools_server/src/server/tools/event_tools.dart';
import 'package:zaptools_server/src/server/websocket_connection.dart';
import 'package:zaptools_server/src/shared/event_tools.dart';
import 'package:zaptools_server/zaptools_server.dart';

class FakeAdapter implements ConnectionAdapter {
  FakeAdapter({this.shouldThrow = false});

  @override
  dynamic websocket;

  bool shouldThrow;
  bool closed = false;
  final List<Map<String, dynamic>> sent = [];

  @override
  void sendEvent(
    String eventName,
    dynamic payload, {
    Map<String, dynamic> headers = const {},
  }) {
    if (shouldThrow) {
      throw StateError('send failed');
    }
    sent.add({
      'eventName': eventName,
      'payload': payload,
      'headers': headers,
    });
  }

  @override
  void close() {
    closed = true;
  }
}

class FakeConnection {
  FakeConnection(this.id, {bool shouldThrow = false})
      : adapter = FakeAdapter(shouldThrow: shouldThrow) {
    connection = WebSocketConnection(id, adapter);
  }

  final String id;
  final FakeAdapter adapter;
  late final WebSocketConnection connection;

  List<Map<String, dynamic>> get notificationMessages => adapter.sent
      .where((message) => message['eventName'] == notificationEvent)
      .map((message) => message['payload'] as Map<String, dynamic>)
      .toList();
}

Future<void> triggerEvent(
  NotificationChannel channel,
  WebSocketConnection connection,
  String eventName,
  dynamic payload,
) {
  return EventCaller(channel.eventBook).triggerEvent(
    EventContext(EventData(eventName, payload, {}), connection),
  );
}

void expectMessage(
  Map<String, dynamic> event, {
  required String? channel,
  required dynamic payload,
  Map<String, dynamic>? headers,
}) {
  expect(event, {
    'type': 'message',
    'status': null,
    'channel': channel,
    'payload': payload,
    'headers': headers ?? <String, dynamic>{},
  });
}

void main() {
  group('NotificationEvent', () {
    test('toMap uses the exact protocol format', () {
      final event = NotificationEvent(
        type: NotificationType.status,
        status: NotificationStatus.connected,
      );

      expect(event.toMap(), {
        'type': 'status',
        'status': 'connected',
        'channel': null,
        'payload': null,
        'headers': <String, dynamic>{},
      });
    });

    test('serializes message fields including headers', () {
      final event = NotificationEvent(
        type: NotificationType.message,
        channel: 'news',
        payload: {'title': 'Hello'},
        headers: {'priority': 'high'},
      );

      expect(event.toMap(), {
        'type': 'message',
        'status': null,
        'channel': 'news',
        'payload': {'title': 'Hello'},
        'headers': {'priority': 'high'},
      });
    });

    test('fromMap parses valid events and round-trips', () {
      final event = NotificationEvent.fromMap({
        'type': 'message',
        'status': null,
        'channel': 'news',
        'payload': {'title': 'Hello'},
        'headers': {'priority': 'high'},
      });

      expect(event.type, NotificationType.message);
      expect(event.status, isNull);
      expect(event.channel, 'news');
      expect(event.payload, {'title': 'Hello'});
      expect(event.headers, {'priority': 'high'});
      expect(event.toMap(), {
        'type': 'message',
        'status': null,
        'channel': 'news',
        'payload': {'title': 'Hello'},
        'headers': {'priority': 'high'},
      });

      final statusEvent = NotificationEvent.fromMap({
        'type': 'status',
        'status': 'error',
        'channel': null,
        'payload': 'boom',
        'headers': <String, dynamic>{},
      });
      expect(statusEvent.type, NotificationType.status);
      expect(statusEvent.status, NotificationStatus.error);
      expect(statusEvent.payload, 'boom');
    });

    test('fromMap normalizes non-map headers to an empty map', () {
      final event = NotificationEvent.fromMap({
        'type': 'message',
        'channel': 'news',
        'payload': 'x',
        'headers': 'not-a-map',
      });

      expect(event.headers, <String, dynamic>{});
    });

    test('fromMap rejects invalid types', () {
      expect(
        () => NotificationEvent.fromMap({'type': 'invalid'}),
        throwsFormatException,
      );
      expect(
        () => NotificationEvent.fromMap(<String, dynamic>{}),
        throwsFormatException,
      );
      expect(
        () => NotificationEvent.fromMap({'type': 1}),
        throwsFormatException,
      );
    });

    test('fromMap rejects invalid statuses', () {
      expect(
        () => NotificationEvent.fromMap({
          'type': 'status',
          'status': 'unknown',
        }),
        throwsFormatException,
      );
      expect(
        () => NotificationEvent.fromMap({
          'type': 'status',
          'status': 1,
        }),
        throwsFormatException,
      );
    });

    test('fromMap accepts missing or null status', () {
      final missing = NotificationEvent.fromMap({'type': 'message'});
      final explicitNull = NotificationEvent.fromMap({
        'type': 'message',
        'status': null,
      });

      expect(missing.status, isNull);
      expect(explicitNull.status, isNull);
    });
  });

  group('normalizeChannel', () {
    test('normalizes null, empty, whitespace and concrete channels', () {
      expect(normalizeChannel(null), allChannel);
      expect(normalizeChannel(''), allChannel);
      expect(normalizeChannel('   '), allChannel);
      expect(normalizeChannel('\t\n '), allChannel);
      expect(normalizeChannel('*all*'), allChannel);
      expect(normalizeChannel(' *all* '), allChannel);
      expect(normalizeChannel(' news '), 'news');
      expect(normalizeChannel('news'), 'news');
    });
  });

  group('NotificationChannel', () {
    late NotificationChannel channel;
    late FakeConnection first;
    late FakeConnection second;

    setUp(() {
      channel = NotificationChannel();
      first = FakeConnection('first');
      second = FakeConnection('second');
    });

    test('creates dynamic channels on subscribe and auto-registers', () {
      expect(channel.channels, isEmpty);

      // Unknown channels return 0 and are not created.
      expect(channel.notify('news', 'nobody'), 0);
      expect(channel.channels, isEmpty);
      expect(channel.connectionsCount, 0);

      channel.subscribe(first.connection, 'news');
      expect(channel.channels, {'news'});
      expect(channel.connectionsCount, 1);

      expect(channel.notify('news', 'hola'), 1);
      expect(first.notificationMessages, hasLength(1));
      expectMessage(
        first.notificationMessages.single,
        channel: 'news',
        payload: 'hola',
      );
      expect(second.notificationMessages, isEmpty);
    });

    test('normalizes channel names on subscribe and notify', () {
      channel.subscribe(first.connection, '  news  ');
      channel.subscribe(second.connection, 'news');
      expect(channel.channels, {'news'});

      expect(channel.notify(' news ', 'hello'), 2);
      expect(second.notificationMessages, hasLength(1));
      expectMessage(
        second.notificationMessages.single,
        channel: 'news',
        payload: 'hello',
      );
    });

    test('subscribe to *all*, empty or blank is a no-op', () {
      final unused = FakeConnection('unused');

      channel.subscribe(unused.connection, '*all*');
      channel.subscribe(unused.connection, '');
      channel.subscribe(unused.connection, '   ');
      channel.subscribe(unused.connection, null);

      expect(channel.connectionsCount, 0);
      expect(channel.channels, isEmpty);
      expect(channel.notify('*all*', 'hello'), 0);
      expect(unused.notificationMessages, isEmpty);
    });

    test('*all*, empty, null and whitespace reach all registered connections',
        () {
      channel.addConnection(first.connection);
      channel.subscribe(first.connection, 'news');
      channel.addConnection(second.connection);

      expect(channel.notify('*all*', 'broadcast'), 2);
      expect(channel.notify('', 'empty'), 2);
      expect(channel.notify(null, 'null-channel'), 2);
      expect(channel.notify('   ', 'spaces'), 2);

      for (final connection in [first, second]) {
        final messages = connection.notificationMessages;
        expect(messages, hasLength(4));
        expect(messages.map((message) => message['channel']).toSet(), {
          '*all*',
        });
        expect(
          messages.map((message) => message['payload']).toList(),
          ['broadcast', 'empty', 'null-channel', 'spaces'],
        );
        for (final message in messages) {
          expectMessage(
            message,
            channel: '*all*',
            payload: message['payload'],
          );
        }
      }

      // Concrete channels still target only their subscribers.
      expect(channel.notify('news', 'only-first'), 1);
      expect(first.notificationMessages, hasLength(5));
      expect(second.notificationMessages, hasLength(4));
    });

    test('supports multiple channels per connection', () {
      channel.addConnection(first.connection);
      channel.subscribe(first.connection, 'news');
      channel.subscribe(first.connection, 'sports');

      expect(channel.channels, {'news', 'sports'});
      expect(channel.notify('news', 'n'), 1);
      expect(channel.notify('sports', 's'), 1);

      final messages = first.notificationMessages;
      expect(messages, hasLength(2));
      expect(messages[0]['channel'], 'news');
      expect(messages[0]['payload'], 'n');
      expect(messages[1]['channel'], 'sports');
      expect(messages[1]['payload'], 's');
    });

    test('unsubscribe removes subscriptions and deletes empty channels', () {
      channel.subscribe(first.connection, 'news');
      channel.subscribe(second.connection, 'news');
      channel.subscribe(first.connection, 'sports');

      expect(channel.notify('news', '1'), 2);

      channel.unsubscribe(first.connection, 'news');
      expect(channel.channels, {'news', 'sports'});
      expect(channel.notify('news', '2'), 1);
      expect(second.notificationMessages, hasLength(2));

      channel.unsubscribe(second.connection, 'news');
      expect(channel.channels, {'sports'});
      expect(channel.notify('news', '3'), 0);

      // Unknown, *all*, empty and null channels are no-ops.
      channel.unsubscribe(first.connection, 'unknown');
      channel.unsubscribe(first.connection, '*all*');
      channel.unsubscribe(first.connection, '');
      channel.unsubscribe(first.connection, null);
      expect(channel.channels, {'sports'});
      expect(channel.notify('sports', '4'), 1);

      channel.unsubscribe(first.connection, 'sports');
      expect(channel.channels, isEmpty);
      expect(channel.notify('sports', '5'), 0);
    });

    test('removeConnection cleans subscriptions and empty channels', () {
      channel.addConnection(first.connection);
      channel.addConnection(second.connection);
      channel.subscribe(first.connection, 'news');
      channel.subscribe(second.connection, 'news');
      channel.subscribe(first.connection, 'only-first');

      channel.removeConnection(first.connection);
      expect(channel.connectionsCount, 1);
      expect(channel.channels, {'news'});
      expect(channel.notify('only-first', 'x'), 0);
      expect(channel.notify('news', 'y'), 1);
      expect(second.notificationMessages, hasLength(1));
      expectMessage(
        second.notificationMessages.single,
        channel: 'news',
        payload: 'y',
      );

      channel.removeConnection(second.connection);
      expect(channel.connectionsCount, 0);
      expect(channel.channels, isEmpty);
      expect(channel.notify('*all*', 'z'), 0);
    });

    test('replacing a connection with the same id clears old subscriptions',
        () {
      final replacement = FakeConnection('first');
      channel.subscribe(first.connection, 'news');
      channel.subscribe(first.connection, 'old-only');
      expect(channel.channels, {'news', 'old-only'});

      channel.addConnection(replacement.connection);

      expect(channel.connectionsCount, 1);
      expect(channel.channels, isEmpty);
      expect(channel.notify('news', 'gone'), 0);
      expect(channel.notify('old-only', 'gone'), 0);
      expect(first.notificationMessages, isEmpty);
      expect(replacement.notificationMessages, isEmpty);

      expect(channel.notify('*all*', 'hello'), 1);
      expect(first.notificationMessages, isEmpty);
      expect(replacement.notificationMessages, hasLength(1));
      expectMessage(
        replacement.notificationMessages.single,
        channel: '*all*',
        payload: 'hello',
      );
    });

    test('late cleanup of a replaced connection does not remove the new one',
        () {
      final replacement = FakeConnection('first');
      channel.subscribe(first.connection, 'news');
      channel.addConnection(replacement.connection);
      channel.subscribe(replacement.connection, 'news');
      channel.subscribe(replacement.connection, 'alerts');
      expect(channel.channels, {'news', 'alerts'});

      channel.removeConnection(first.connection);

      expect(channel.connectionsCount, 1);
      expect(channel.channels, {'news', 'alerts'});
      expect(channel.notify('news', 'still'), 1);
      expect(replacement.notificationMessages, hasLength(1));
      expectMessage(
        replacement.notificationMessages.single,
        channel: 'news',
        payload: 'still',
      );
      expect(first.notificationMessages, isEmpty);

      // A stale unsubscribe is also ignored.
      channel.unsubscribe(first.connection, 'news');
      expect(channel.notify('news', 'still-2'), 1);
      expect(replacement.notificationMessages, hasLength(2));

      channel.removeConnection(replacement.connection);
      expect(channel.connectionsCount, 0);
      expect(channel.channels, isEmpty);
      expect(channel.notify('*all*', 'nobody'), 0);
    });

    test('subscribe from a stale replacement instance is ignored', () {
      final replacement = FakeConnection('first');
      channel.subscribe(first.connection, 'news');
      channel.subscribe(first.connection, 'alerts');
      expect(channel.channels, {'news', 'alerts'});

      // The active connection owns the id, so the other instance is stale and
      // its subscribe must not replace the active connection or clear its
      // subscriptions.
      channel.subscribe(replacement.connection, 'sports');

      expect(channel.connectionsCount, 1);
      expect(channel.channels, {'news', 'alerts'});
      expect(channel.notify('sports', 'goal'), 0);
      expect(replacement.notificationMessages, isEmpty);

      expect(channel.notify('news', 'still'), 1);
      expect(first.notificationMessages, hasLength(1));
      expectMessage(
        first.notificationMessages.single,
        channel: 'news',
        payload: 'still',
      );
      expect(replacement.notificationMessages, isEmpty);

      // Late cleanup and retries from the stale instance cannot recover the id
      // or affect the current connection.
      channel.removeConnection(replacement.connection);
      channel.subscribe(replacement.connection, 'sports');
      expect(channel.connectionsCount, 1);
      expect(channel.channels, {'news', 'alerts'});
      expect(channel.notify('sports', 'still-gone'), 0);

      expect(channel.notify('alerts', 'still'), 1);
      expect(first.notificationMessages, hasLength(2));
      expectMessage(
        first.notificationMessages.last,
        channel: 'alerts',
        payload: 'still',
      );
      expect(replacement.notificationMessages, isEmpty);
    });

    test('isolates send errors per connection', () {
      final broken = FakeConnection('broken', shouldThrow: true);
      channel.addConnection(broken.connection);
      channel.addConnection(first.connection);

      expect(channel.notify('*all*', 'hello'), 1);
      expect(first.notificationMessages, hasLength(1));
      expect(first.notificationMessages.single['payload'], 'hello');

      channel.subscribe(broken.connection, 'news');
      channel.subscribe(first.connection, 'news');
      expect(channel.channels, {'news'});
      expect(channel.notify('news', 'world'), 1);
      expect(first.notificationMessages, hasLength(2));
      expect(first.notificationMessages.last['payload'], 'world');
      expect(broken.notificationMessages, isEmpty);
    });

    test('includes payload and headers in message notifications', () {
      channel.subscribe(first.connection, 'news');
      final payload = {'title': 'Hello', 'count': 2};
      final headers = {'priority': 'high'};

      expect(channel.notify('news', payload, headers: headers), 1);
      expect(first.notificationMessages.single, {
        'type': 'message',
        'status': null,
        'channel': 'news',
        'payload': payload,
        'headers': headers,
      });
      expect(first.adapter.sent.single['eventName'], notificationEvent);

      expect(channel.notify('news', null), 1);
      expectMessage(
        first.notificationMessages.last,
        channel: 'news',
        payload: null,
      );
    });

    test('connected internal handler sends status connected', () {
      channel.addConnection(first.connection);

      triggerEvent(channel, first.connection, 'connected', {});
      expect(first.notificationMessages.single, {
        'type': 'status',
        'status': 'connected',
        'channel': null,
        'payload': null,
        'headers': <String, dynamic>{},
      });
    });

    test('error internal handler sends status error with payload', () {
      channel.addConnection(first.connection);

      triggerEvent(channel, first.connection, 'error', {'message': 'boom'});
      expect(first.notificationMessages.single, {
        'type': 'status',
        'status': 'error',
        'channel': null,
        'payload': {'message': 'boom'},
        'headers': <String, dynamic>{},
      });
    });

    test('never sends disconnected status from the server', () {
      channel.addConnection(first.connection);
      final processor = EventProcessor(
        EventCaller(channel.eventBook),
        first.connection,
      );

      triggerEvent(channel, first.connection, 'disconnected', {});
      processor.notifyDisconnected();
      channel.removeConnection(first.connection);

      expect(first.adapter.sent, isEmpty);
    });

    test('works with EventProcessor for connected status', () {
      channel.addConnection(first.connection);
      final processor = EventProcessor(
        EventCaller(channel.eventBook),
        first.connection,
      );

      processor.notifyConnected();
      processor.notifyDisconnected();

      expect(first.notificationMessages, hasLength(1));
      expect(first.notificationMessages.single['type'], 'status');
      expect(first.notificationMessages.single['status'], 'connected');
    });

    test('internal status handlers isolate send errors', () {
      final broken = FakeConnection('broken', shouldThrow: true);
      channel.addConnection(broken.connection);

      expect(
        () => triggerEvent(channel, broken.connection, 'connected', {}),
        returnsNormally,
      );
      expect(
        () => triggerEvent(channel, broken.connection, 'error', 'boom'),
        returnsNormally,
      );
    });

    test('subscription handlers extract channels from map and string payloads',
        () {
      channel.addConnection(first.connection);

      triggerEvent(
        channel,
        first.connection,
        subscribeEvent,
        {'channel': 'news'},
      );
      expect(channel.channels, {'news'});
      expect(channel.notify('news', '1'), 1);

      triggerEvent(channel, first.connection, subscribeEvent, '  sports  ');
      expect(channel.channels, {'news', 'sports'});
      expect(channel.notify('sports', '2'), 1);

      triggerEvent(
        channel,
        first.connection,
        unsubscribeEvent,
        {'channel': ' news '},
      );
      expect(channel.channels, {'sports'});
      expect(channel.notify('news', '3'), 0);

      triggerEvent(channel, first.connection, unsubscribeEvent, 'sports');
      expect(channel.channels, isEmpty);
      expect(channel.notify('sports', '4'), 0);
    });

    test('subscription handlers ignore *all*, empty, null and invalid payloads',
        () {
      final unused = FakeConnection('unused');

      for (final payload in [
        null,
        '',
        '   ',
        '*all*',
        42,
        {'channel': null},
        {'channel': 5},
        {'other': 'x'},
        <dynamic>[],
      ]) {
        triggerEvent(channel, unused.connection, subscribeEvent, payload);
      }

      expect(channel.connectionsCount, 0);
      expect(channel.channels, isEmpty);
      expect(channel.notify('*all*', 'x'), 0);

      channel.addConnection(first.connection);
      triggerEvent(
        channel,
        first.connection,
        subscribeEvent,
        {'channel': '*all*'},
      );
      expect(channel.channels, isEmpty);
      expect(channel.notify('*all*', 'y'), 1);
    });

    test('event book is isolated per channel', () {
      final other = NotificationChannel();
      expect(channel.eventBook, isNot(same(other.eventBook)));

      channel.addConnection(first.connection);
      triggerEvent(channel, first.connection, 'connected', {});
      expect(first.notificationMessages, hasLength(1));
      expect(other.connectionsCount, 0);
    });
  });
}

import 'dart:async';
import 'dart:developer';
import 'dart:io';

import '../../notifications/notification_channel.dart';
import '../../shared/event_tools.dart';
import '../../shared/helper.dart';
import '../adapter/adapters.dart';
import '../tools/event_context.dart';
import '../tools/event_tools.dart';
import '../tools/id_controller.dart';
import '../websocket_connection.dart';

/// Connects an [HttpRequest] to a [NotificationChannel].
///
/// It is the notification counterpart of [IOConnector]: incoming messages are
/// dispatched only to the channel's internal event book (subscriptions and
/// internal status events) and the connection receives a `connected` status
/// notification as soon as it is registered.
class IONotificationConnector {
  IONotificationConnector(
    this.request,
    this.channel, {
    this.idStrategy = const DefaultIDStrategy(),
    this.connectionId,
  });

  final HttpRequest request;
  final NotificationChannel channel;
  final ZapIdStrategy idStrategy;
  final String? connectionId;

  StreamSubscription? subscription;
  WebSocketConnection? _connection;

  Future<void> start() async {
    final websocket = await WebSocketTransformer.upgrade(request);
    final adapter = IOadapter(websocket);
    final eventCaller = EventCaller(channel.eventBook);
    final id = idStrategy.eval(
      connectionId ?? request.uri.queryParameters['id'],
    );
    final wsConn = WebSocketConnection(id, adapter);
    _connection = wsConn;
    channel.addConnection(wsConn);

    void cleanup() {
      channel.removeConnection(wsConn);
      if (identical(_connection, wsConn)) {
        _connection = null;
      }
    }

    eventCaller.triggerEvent(
      EventContext(EventData('connected', {}, {}), wsConn),
    );

    subscription = websocket.listen(
      (data) {
        try {
          final eventData = Validators.convertAndValidate(data);
          eventCaller.triggerEvent(EventContext(eventData, wsConn));
        } catch (e, stackTrace) {
          log(
            'Error processing notification message',
            name: 'IONotificationConnector',
            error: e,
            stackTrace: stackTrace,
          );
        }
      },
      onDone: () {
        subscription?.cancel();
        cleanup();
      },
      onError: (Object error, StackTrace stackTrace) {
        log(
          'WebSocket error',
          name: 'IONotificationConnector',
          error: error,
          stackTrace: stackTrace,
        );
        cleanup();
      },
    );
  }

  void close() {
    subscription?.cancel();
    final connection = _connection;
    if (connection != null) {
      channel.removeConnection(connection);
      _connection = null;
    }
  }
}

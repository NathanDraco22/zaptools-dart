import 'dart:async';
import 'dart:developer';
import 'dart:io';

import '../../notifications/notification_channel.dart';
import '../../shared/event_tools.dart';
import '../../shared/helper.dart';
import '../adapter/adapters.dart';
import '../tools/event_context.dart';
import '../tools/event_register.dart';
import '../tools/event_tools.dart';
import '../tools/id_controller.dart';
import '../websocket_connection.dart';

/// Connects an [HttpRequest] to a [NotificationChannel].
///
/// It is the notification counterpart of [IOConnector]: incoming messages are
/// dispatched to the channel's internal event book (subscriptions and internal
/// status events). When an [EventRegister] is provided, regular application
/// events and lifecycle events (`connected`, `disconnected`, `error`) are also
/// dispatched to it; reserved subscription events are never exposed to the
/// application register. The connection receives a `connected` status
/// notification as soon as it is registered.
class IONotificationConnector {
  IONotificationConnector(
    this.request,
    this.channel, {
    this.idStrategy = const DefaultIDStrategy(),
    this.connectionId,
    this.eventRegister,
  });

  final HttpRequest request;
  final NotificationChannel channel;
  final ZapIdStrategy idStrategy;
  final String? connectionId;
  final EventRegister? eventRegister;

  StreamSubscription? subscription;
  WebSocketConnection? _connection;
  WebSocketConnection? _sessionConnection;
  EventCaller? _channelCaller;
  EventCaller? _userCaller;
  Future<void> _pending = Future<void>.value();
  bool _ended = false;

  Future<void> start() async {
    final websocket = await WebSocketTransformer.upgrade(request);
    final adapter = IOadapter(websocket);
    final channelCaller = EventCaller(channel.eventBook);
    final userCaller =
        eventRegister == null ? null : EventCaller(eventRegister!.eventBook);
    final id = idStrategy.eval(
      connectionId ?? request.uri.queryParameters['id'],
    );
    final wsConn = WebSocketConnection(id, adapter);
    _connection = wsConn;
    _sessionConnection = wsConn;
    _channelCaller = channelCaller;
    _userCaller = userCaller;
    channel.addConnection(wsConn);

    await channelCaller.triggerEvent(
      EventContext(EventData('connected', {}, {}), wsConn),
    );
    await _dispatchUserEvent(EventData('connected', {}, {}));

    subscription = websocket.listen(
      (data) => _enqueue(() => _handleData(data)),
      onDone: () => _enqueue(_handleClosed),
      onError: (Object error, StackTrace stackTrace) {
        _enqueue(() async {
          log(
            'WebSocket error',
            name: 'IONotificationConnector',
            error: error,
            stackTrace: stackTrace,
          );
          await _dispatchUserEvent(
            EventData('error', error.toString(), {}),
            notifyError: false,
          );
          await _handleClosed();
        });
      },
    );
  }

  void _enqueue(Future<void> Function() action) {
    _pending = _pending.then((_) => action()).catchError(
      (Object error, StackTrace stackTrace) {
        log(
          'Error processing notification message',
          name: 'IONotificationConnector',
          error: error.toString(),
          stackTrace: stackTrace,
        );
      },
    );
  }

  Future<void> _dispatchChannelError(String detail) async {
    final channelCaller = _channelCaller;
    final connection = _sessionConnection;
    if (channelCaller == null || connection == null) return;
    try {
      await channelCaller.triggerEvent(
        EventContext(EventData('error', detail, {}), connection),
      );
    } catch (e, stackTrace) {
      log(
        'Error handling channel "error" event',
        name: 'IONotificationConnector',
        error: e.toString(),
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _dispatchUserEvent(
    EventData eventData, {
    bool notifyError = true,
  }) async {
    final userCaller = _userCaller;
    final connection = _sessionConnection;
    if (userCaller == null || connection == null) return;
    try {
      await userCaller.triggerEvent(EventContext(eventData, connection));
    } catch (e, stackTrace) {
      log(
        'Error handling event "${eventData.name}"',
        name: 'IONotificationConnector',
        error: e.toString(),
        stackTrace: stackTrace,
      );
      if (notifyError) {
        final detail =
            'An error occurred in the event "${eventData.name}" \n $e';
        await _dispatchChannelError(detail);
        await _dispatchUserEvent(
          EventData('error', detail, {}),
          notifyError: false,
        );
      }
    }
  }

  Future<void> _handleData(dynamic data) async {
    final channelCaller = _channelCaller;
    final connection = _sessionConnection;
    final userCaller = _userCaller;
    if (channelCaller == null || connection == null) return;
    try {
      final eventData = Validators.convertAndValidate(data);
      if (eventData.name == subscribeEvent ||
          eventData.name == unsubscribeEvent) {
        // Subscription events belong exclusively to the channel's internal
        // event book and are never exposed to application handlers.
        await channelCaller.triggerEvent(EventContext(eventData, connection));
        return;
      }
      await channelCaller.triggerEvent(EventContext(eventData, connection));
      if (userCaller != null) {
        await _dispatchUserEvent(eventData);
      }
    } catch (e, stackTrace) {
      log(
        'Error processing notification message',
        name: 'IONotificationConnector',
        error: e.toString(),
        stackTrace: stackTrace,
      );
    }
  }

  void _cleanupConnection() {
    final connection = _connection;
    if (connection != null) {
      channel.removeConnection(connection);
      _connection = null;
    }
  }

  Future<void> _handleClosed() async {
    if (_ended) return;
    _ended = true;
    _cleanupConnection();
    await _dispatchUserEvent(EventData('disconnected', {}, {}));
  }

  void close() {
    subscription?.cancel();
    subscription = null;
    final connection = _connection;
    _cleanupConnection();
    _enqueue(_handleClosed);
    if (connection != null) {
      try {
        connection.close();
      } catch (e, stackTrace) {
        log(
          'Error closing notification connection',
          name: 'IONotificationConnector',
          error: e.toString(),
          stackTrace: stackTrace,
        );
      }
    }
  }
}

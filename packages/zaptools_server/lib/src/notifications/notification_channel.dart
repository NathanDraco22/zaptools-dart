import 'dart:developer';

import '../server/tools/event_context.dart';
import '../server/tools/event_tools.dart';
import '../server/websocket_connection.dart';
import 'notification_event.dart';

export 'notification_event.dart';

/// Server-side notification hub.
///
/// Connections are registered by the server/notification connectors. Every
/// registered connection receives [allChannel] notifications; concrete
/// channels are created dynamically when a connection subscribes to them.
class NotificationChannel {
  final Map<String, WebSocketConnection> _connections = {};
  final Map<String, Set<String>> _channels = {};
  final ServerEventBook _eventBook = ServerEventBook();

  NotificationChannel() {
    // Internal handlers live in their own event book, isolated from the
    // application's [EventRegister] / [ServerEventBook].
    _eventBook.saveEvent(ServerEvent('connected', _onConnected));
    _eventBook.saveEvent(ServerEvent('error', _onError));
    _eventBook.saveEvent(ServerEvent(subscribeEvent, _onSubscribe));
    _eventBook.saveEvent(ServerEvent(unsubscribeEvent, _onUnsubscribe));
  }

  /// Event book holding the internal notification handlers.
  ServerEventBook get eventBook => _eventBook;

  /// Convenience [EventCaller] bound to [eventBook].
  EventCaller get eventCaller => EventCaller(_eventBook);

  /// Number of currently registered connections.
  int get connectionsCount => _connections.length;

  /// Names of the currently active (non-empty) channels.
  Set<String> get channels => Set.unmodifiable(_channels.keys);

  /// Registers a connection so it receives [allChannel] notifications.
  ///
  /// If a different connection instance with the same id is already registered,
  /// its subscriptions are discarded so the new connection does not inherit
  /// them.
  void addConnection(WebSocketConnection connection) {
    final existing = _connections[connection.id];
    if (existing != null && !identical(existing, connection)) {
      _removeSubscriptions(connection.id);
    }
    _connections[connection.id] = connection;
  }

  /// Removes a connection and every subscription it owned.
  ///
  /// If [connection] is a stale instance that was already replaced by another
  /// connection with the same id, this is a no-op and does not affect the
  /// current connection.
  void removeConnection(WebSocketConnection connection) {
    if (!identical(_connections[connection.id], connection)) return;
    _connections.remove(connection.id);
    _removeSubscriptions(connection.id);
  }

  void _removeSubscriptions(String connectionId) {
    final emptyChannels = <String>[];
    _channels.forEach((name, connectionIds) {
      connectionIds.remove(connectionId);
      if (connectionIds.isEmpty) emptyChannels.add(name);
    });
    for (final name in emptyChannels) {
      _channels.remove(name);
    }
  }

  /// Subscribes [connection] to [channel].
  ///
  /// Subscribing to [allChannel] (including `null`, empty or whitespace-only
  /// values) is a no-op. The connection is registered automatically if its id
  /// is not registered yet. If the id is already owned by a different
  /// connection instance, the call is ignored so a stale instance cannot
  /// replace the active connection or clear its subscriptions.
  void subscribe(WebSocketConnection connection, String? channel) {
    final normalized = normalizeChannel(channel);
    if (normalized == allChannel) return;
    final registered = _connections[connection.id];
    if (registered == null) {
      addConnection(connection);
    } else if (!identical(registered, connection)) {
      return;
    }
    _channels.putIfAbsent(normalized, () => <String>{}).add(connection.id);
  }

  /// Removes [connection] from [channel], deleting the channel if it is empty.
  void unsubscribe(WebSocketConnection connection, String? channel) {
    final normalized = normalizeChannel(channel);
    if (normalized == allChannel) return;
    if (!identical(_connections[connection.id], connection)) return;
    final connectionIds = _channels[normalized];
    if (connectionIds == null) return;
    connectionIds.remove(connection.id);
    if (connectionIds.isEmpty) {
      _channels.remove(normalized);
    }
  }

  /// Sends a notification to [channel] and returns the number of successful
  /// deliveries.
  ///
  /// [allChannel] (and `null`, empty or whitespace-only values) targets every
  /// registered connection. Unknown channels return `0` and do not create a
  /// channel. Delivery errors are isolated per connection.
  int notify(String? channel, dynamic payload,
      {Map<String, dynamic>? headers}) {
    final normalized = normalizeChannel(channel);
    final List<WebSocketConnection> targets;
    if (normalized == allChannel) {
      targets = _connections.values.toList();
    } else {
      final connectionIds = _channels[normalized];
      if (connectionIds == null || connectionIds.isEmpty) return 0;
      targets = <WebSocketConnection>[];
      for (final connectionId in connectionIds.toList()) {
        final connection = _connections[connectionId];
        if (connection != null) targets.add(connection);
      }
    }
    if (targets.isEmpty) return 0;

    final notification = NotificationEvent(
      type: NotificationType.message,
      channel: normalized,
      payload: payload,
      headers: headers ?? <String, dynamic>{},
    );

    var sent = 0;
    for (final connection in targets) {
      if (_sendNotification(connection, notification)) sent++;
    }
    return sent;
  }

  bool _sendNotification(
    WebSocketConnection connection,
    NotificationEvent notification,
  ) {
    try {
      connection.send(notificationEvent, notification.toMap());
      return true;
    } catch (e, stackTrace) {
      log(
        'Error sending notification to connection: ${connection.id}',
        name: 'NotificationChannel',
        error: e,
        stackTrace: stackTrace,
      );
      return false;
    }
  }

  void _onConnected(EventContext context) {
    _sendNotification(
      context.connection,
      NotificationEvent(
        type: NotificationType.status,
        status: NotificationStatus.connected,
      ),
    );
  }

  void _onError(EventContext context) {
    _sendNotification(
      context.connection,
      NotificationEvent(
        type: NotificationType.status,
        status: NotificationStatus.error,
        payload: context.payload,
      ),
    );
  }

  void _onSubscribe(EventContext context) {
    subscribe(context.connection, _extractChannel(context.payload));
  }

  void _onUnsubscribe(EventContext context) {
    unsubscribe(context.connection, _extractChannel(context.payload));
  }

  static String _extractChannel(dynamic payload) {
    if (payload is Map) {
      final channel = payload['channel'];
      return normalizeChannel(channel is String ? channel : null);
    }
    if (payload is String) {
      return normalizeChannel(payload);
    }
    return allChannel;
  }
}

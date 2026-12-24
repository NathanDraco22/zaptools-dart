import 'dart:async';
import 'dart:convert';
import 'dart:developer';

import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:zaptools_client/src/notifications/notification_event.dart';

/// Callback invoked for every notification event.
typedef NotificationCallback = void Function(NotificationEvent event);

const String _notificationEvent = '__zap_notification';
const String _subscribeEvent = '__zap_subscribe';
const String _unsubscribeEvent = '__zap_unsubscribe';

/// Client for the Zaptools notification protocol.
///
/// Supports both callbacks ([onNotification]) and a stream ([notifications]).
/// Both APIs receive the same events, including the synthesized
/// [NotificationStatus.disconnected] event emitted when the session ends.
class ZapNotificationClient {
  ZapNotificationClient(this.url);

  /// URL used for connecting to the server.
  final Uri url;

  ({WebSocketSink webSocketSink, Stream<dynamic> stream})? _session;
  StreamSubscription<dynamic>? _subscription;
  StreamController<NotificationEvent> _controller = StreamController<NotificationEvent>();
  final List<NotificationCallback> _callbacks = [];
  int _token = 0;
  bool _disconnectedEmitted = false;
  Completer<void>? _disconnectedCompleter;

  /// Whether the client currently has an open session.
  bool get isConnected => _session != null && _subscription != null;

  /// Stream of notification events.
  ///
  /// This is a single-subscription stream. Events emitted before a listener
  /// subscribes are buffered and delivered once listening starts.
  Stream<NotificationEvent> get notifications => _controller.stream;

  /// Registers [callback] to be invoked for every notification event.
  ///
  /// Callbacks are kept across reconnections.
  void onNotification(NotificationCallback callback) {
    _callbacks.add(callback);
  }

  /// Connects to the notification server.
  ///
  /// The optional [protocols] parameter is the same as `WebSocket.connect`.
  Future<void> connect({Iterable<String>? protocols}) async {
    if (_session != null) {
      await disconnect();
    }
    log('Connecting...', name: 'Zap');
    late WebSocketChannel channel;
    try {
      channel = WebSocketChannel.connect(url, protocols: protocols);
      await channel.ready;
    } catch (e) {
      log(
        'Failed connection to the notification server',
        name: 'Zap',
        error: e.toString(),
      );
      throw Exception('Unable to connect to the server\n${e.toString()}');
    }

    if (_controller.isClosed) {
      _controller = StreamController<NotificationEvent>();
    }
    final token = ++_token;
    _disconnectedEmitted = false;
    _disconnectedCompleter = Completer<void>();
    _session = (webSocketSink: channel.sink, stream: channel.stream);
    _subscription = channel.stream.listen(
      (dynamic data) => _handleMessage(data, token),
      onError: (Object error, StackTrace stackTrace) {
        log(
          'Error receiving data from the notification server',
          name: 'Zap',
          error: error.toString(),
          stackTrace: stackTrace,
        );
        _handleDisconnected(token);
      },
      onDone: () => _handleDisconnected(token),
      cancelOnError: true,
    );
    log('Connected to the notification server at $url', name: 'Zap');
  }

  /// Closes the current websocket session, if any.
  ///
  /// When the session closes, a single
  /// [NotificationStatus.disconnected] event is emitted before the
  /// [notifications] stream closes.
  Future<void> disconnect() async {
    final session = _session;
    final completer = _disconnectedCompleter;
    if (session == null) return;
    try {
      await session.webSocketSink.close();
    } catch (e) {
      log(
        'Error closing the notification connection',
        name: 'Zap',
        error: e.toString(),
      );
    }
    if (completer != null && !completer.isCompleted) {
      await completer.future;
    }
  }

  /// Subscribes to notifications sent to [channel].
  ///
  /// Throws an [Exception] if the client is not connected.
  Future<void> subscribe(String channel) => _sendControl(_subscribeEvent, channel);

  /// Unsubscribes from notifications sent to [channel].
  ///
  /// Throws an [Exception] if the client is not connected.
  Future<void> unsubscribe(String channel) => _sendControl(_unsubscribeEvent, channel);

  Future<void> _sendControl(String eventName, String channel) async {
    final session = _session;
    if (session == null) {
      throw Exception('ZapNotificationClient is not connected to the server');
    }
    final message = json.encode({
      'eventName': eventName,
      'payload': {'channel': channel},
    });
    try {
      session.webSocketSink.add(message);
    } catch (e) {
      throw Exception(
        'ZapNotificationClient is not connected to the server\n${e.toString()}',
      );
    }
  }

  void _handleMessage(dynamic data, int token) {
    if (token != _token) return;
    try {
      final decoded = json.decode(data);
      if (decoded is! Map) return;
      if (decoded['eventName'] != _notificationEvent) return;
      final payload = decoded['payload'];
      if (payload is! Map) {
        log('Notification payload must be an object', name: 'Zap');
        return;
      }
      final event = NotificationEvent.fromMap(Map<String, dynamic>.from(payload));
      _emit(event);
    } catch (e, stackTrace) {
      log(
        'Error parsing notification from server',
        name: 'Zap',
        error: e.toString(),
        stackTrace: stackTrace,
      );
    }
  }

  void _handleDisconnected(int token) {
    if (token != _token || _disconnectedEmitted) return;
    _disconnectedEmitted = true;
    _session = null;
    _subscription = null;
    _emit(
      NotificationEvent(
        type: NotificationType.status,
        status: NotificationStatus.disconnected,
      ),
    );
    final controller = _controller;
    if (!controller.isClosed) {
      unawaited(controller.close());
    }
    final completer = _disconnectedCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }

  void _emit(NotificationEvent event) {
    for (final callback in List<NotificationCallback>.of(_callbacks)) {
      try {
        callback(event);
      } catch (e, stackTrace) {
        log(
          'Error in notification callback',
          name: 'Zap',
          error: e.toString(),
          stackTrace: stackTrace,
        );
      }
    }
    if (!_controller.isClosed) {
      _controller.add(event);
    }
  }
}

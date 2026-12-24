import 'dart:async';
import 'dart:convert';
import 'dart:developer';

import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:zaptools_client/src/client/reconnect.dart';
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
  ZapNotificationClient(this.url) {
    _reconnect = ReconnectRunner(
      connect: ({Iterable<String>? protocols}) => _open(protocols: protocols),
      isConnected: () => isConnected,
    );
  }

  /// URL used for connecting to the server.
  final Uri url;

  late final ReconnectRunner _reconnect;
  final Set<String> _subscriptions = {};
  bool _disconnectRequested = false;
  int _requestToken = 0;

  ({WebSocketSink webSocketSink, Stream<dynamic> stream})? _session;
  StreamSubscription<dynamic>? _subscription;
  StreamController<NotificationEvent> _controller =
      StreamController<NotificationEvent>();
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
    _reconnect.cancelPending();
    try {
      await _open(protocols: protocols);
    } catch (_) {
      _reconnect.resumeIfEnabled();
      rethrow;
    }
  }

  Future<void> _open({Iterable<String>? protocols}) async {
    final requestToken = ++_requestToken;
    if (_session != null) {
      _disconnectRequested = true;
      await _closeCurrentSession();
      if (requestToken != _requestToken) return;
    }
    _disconnectRequested = false;
    _reconnect.rememberProtocols(protocols);
    log('Connecting...', name: 'Zap');
    WebSocketChannel? channel;
    try {
      channel = WebSocketChannel.connect(url, protocols: protocols);
      await channel.ready;
    } catch (e) {
      if (requestToken != _requestToken) {
        try {
          await channel?.sink.close();
        } catch (_) {}
        return;
      }
      log(
        'Failed connection to the notification server',
        name: 'Zap',
        error: e.toString(),
      );
      throw Exception('Unable to connect to the server\n${e.toString()}');
    }
    final connectedChannel = channel;
    if (requestToken != _requestToken) {
      try {
        await connectedChannel.sink.close();
      } catch (_) {}
      return;
    }

    if (_controller.isClosed) {
      _controller = StreamController<NotificationEvent>();
    }
    final token = ++_token;
    _disconnectedEmitted = false;
    _disconnectedCompleter = Completer<void>();
    _session = (
      webSocketSink: connectedChannel.sink,
      stream: connectedChannel.stream,
    );
    _subscription = connectedChannel.stream.listen(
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
    _reconnect.sessionEstablished();
    await _restoreSubscriptions();
    log('Connected to the notification server at $url', name: 'Zap');
  }

  Future<void> _closeCurrentSession() async {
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

  /// Enables automatic reconnection after an unexpected connection loss.
  ///
  /// Subscriptions made with [subscribe] are restored automatically after a
  /// successful reconnection.
  void enableAutoReconnect({
    ReconnectPolicy policy = const ReconnectPolicy(),
    Iterable<String>? protocols,
  }) {
    _reconnect.enable(policy: policy, protocols: protocols);
  }

  /// Disables automatic reconnection and cancels any pending attempt.
  void disableAutoReconnect() {
    if (_reconnect.isAttemptInFlight) {
      _requestToken++;
    }
    _reconnect.disable();
  }

  /// Whether automatic reconnection is enabled.
  bool get isAutoReconnectEnabled => _reconnect.isEnabled;

  /// Waits [period] and performs a single reconnection attempt.
  ///
  /// A pending automatic retry timer is cancelled and any in-flight automatic
  /// attempt is invalidated. Connection losses during the wait are absorbed by
  /// this manual attempt instead of triggering a parallel automatic retry. If
  /// the client is already connected when [period] elapses, the live session is
  /// kept and no new socket is opened.
  Future<void> tryReConnect(Duration period,
      {Iterable<String>? protocols}) async {
    _requestToken++;
    await _reconnect.tryReConnect(period, protocols: protocols);
  }

  /// Closes the current websocket session, if any.
  ///
  /// When the session closes, a single
  /// [NotificationStatus.disconnected] event is emitted before the
  /// [notifications] stream closes.
  Future<void> disconnect() async {
    _disconnectRequested = true;
    _requestToken++;
    _reconnect.cancelPending();
    await _closeCurrentSession();
  }

  /// Sends a normal Zaptools event over the notification websocket.
  ///
  /// The wire format matches [ZapConsumer.sendEvent]:
  /// `{"eventName": ..., "payload": ..., "headers": ...}` (headers are omitted
  /// when not provided).
  ///
  /// Throws an [Exception] if the client is not connected. Events are not
  /// queued offline.
  Future<void> sendEvent(
    String eventName,
    dynamic payload, {
    Map<String, dynamic>? headers,
  }) async {
    final session = _session;
    if (session == null) {
      throw Exception('ZapNotificationClient is not connected to the server');
    }
    final data = {
      'eventName': eventName,
      'payload': payload,
      if (headers != null) 'headers': headers,
    };
    try {
      session.webSocketSink.add(json.encode(data));
    } catch (e) {
      throw Exception(
        'ZapNotificationClient is not connected to the server\n${e.toString()}',
      );
    }
  }

  /// Subscribes to notifications sent to [channel].
  ///
  /// Throws an [Exception] if the client is not connected. The subscription is
  /// remembered and restored automatically after a reconnection.
  Future<void> subscribe(String channel) async {
    await _sendControl(_subscribeEvent, channel);
    _subscriptions.add(channel);
  }

  /// Unsubscribes from notifications sent to [channel].
  ///
  /// Throws an [Exception] if the client is not connected.
  Future<void> unsubscribe(String channel) async {
    await _sendControl(_unsubscribeEvent, channel);
    _subscriptions.remove(channel);
  }

  Future<void> _restoreSubscriptions() async {
    for (final channel in List<String>.of(_subscriptions)) {
      try {
        await _sendControl(_subscribeEvent, channel);
      } catch (e) {
        log(
          'Failed to restore subscription for channel "$channel"',
          name: 'Zap',
          error: e.toString(),
        );
      }
    }
  }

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
      final event =
          NotificationEvent.fromMap(Map<String, dynamic>.from(payload));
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
    if (!_disconnectRequested) {
      _reconnect.sessionLost();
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

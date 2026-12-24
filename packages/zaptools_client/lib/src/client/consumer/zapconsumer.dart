import 'dart:async';
import 'dart:convert';
import 'dart:developer';

import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:zaptools_client/src/shared/event_tools.dart';
import 'package:zaptools_client/src/shared/helper.dart';
import 'package:zaptools_client/zaptools_client.dart';

import '../reconnect.dart';
import 'zapclient.dart';

/// A client based on Callbacks.
///
/// Provides Callbacks for the events and state of connection.
class ZapConsumer extends ZapClient {
  ZapConsumer(
    super.url,
  ) : _eventBook = EventBook() {
    _reconnect = ReconnectRunner(
      connect: ({Iterable<String>? protocols}) => _open(protocols: protocols),
      isConnected: () => isConnected,
    );
  }

  late final ReconnectRunner _reconnect;
  bool _disconnectRequested = false;
  int _requestToken = 0;
  int _sessionToken = 0;

  Function(ZapClientState state)? _connectionListener;
  final EventBook _eventBook;

  EventCallback? _onAnyEvent;

  SessionRecord? _session;
  StreamSubscription? _subscription;

  ZapClientState _currentConnectionState = ZapClientState.offline;

  /// Returns true if the client is connected to the server
  bool get isConnected => currentConnectionState == ZapClientState.online;

  /// returns the current connection state
  @override
  ZapClientState get currentConnectionState => _currentConnectionState;

  @override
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
    _disconnectRequested = false;
    _reconnect.rememberProtocols(protocols);
    log("Connecting...", name: "Zap");
    Future.microtask(() {
      if (requestToken != _requestToken) return;
      _shareConnectionState(ZapClientState.connecting);
    });

    final previousSession = _session;
    final previousSubscription = _subscription;
    if (previousSession != null || previousSubscription != null) {
      _sessionToken++;
      _session = null;
      _subscription = null;
      try {
        await previousSubscription?.cancel();
      } catch (_) {}
      try {
        await previousSession?.webSocketSink.close();
      } catch (e) {
        log(
          "Error closing the previous connection",
          name: "Zap",
          error: e.toString(),
        );
      }
      if (requestToken != _requestToken) return;
    }

    WebSocketChannel? channel;
    try {
      channel = WebSocketChannel.connect(url, protocols: protocols);
      await channel.ready;
    } catch (e) {
      if (requestToken != _requestToken) return;
      log("Failed connection to the server", name: "Zap", error: e.toString());
      Future.microtask(() {
        if (requestToken == _requestToken) {
          _shareConnectionState(ZapClientState.error);
        }
      });
      throw Exception("Unable to connect to the server\n${e.toString()}");
    }
    final connectedChannel = channel;
    if (requestToken != _requestToken) {
      try {
        await connectedChannel.sink.close();
      } catch (_) {}
      return;
    }
    _session = (
      webSocketSink: connectedChannel.sink,
      stream: connectedChannel.stream,
    );
    final sessionToken = ++_sessionToken;
    _start(sessionToken);
    _reconnect.sessionEstablished();
  }

  @override
  Future<void> disconnect() async {
    _disconnectRequested = true;
    _requestToken++;
    _reconnect.cancelPending();
    final session = _session;
    if (session == null) {
      if (_currentConnectionState != ZapClientState.offline) {
        _shareConnectionState(ZapClientState.offline);
      }
      return;
    }
    await session.webSocketSink.close();
  }

  /// Enables automatic reconnection after an unexpected connection loss.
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
      if (_session == null &&
          _currentConnectionState != ZapClientState.offline) {
        _shareConnectionState(ZapClientState.offline);
      }
    }
    _reconnect.disable();
  }

  /// Whether automatic reconnection is enabled.
  bool get isAutoReconnectEnabled => _reconnect.isEnabled;

  /// Waits [period] and performs a single reconnection attempt.
  ///
  /// While waiting, connection losses are absorbed by the manual attempt
  /// instead of triggering a parallel automatic retry. If the consumer is
  /// already connected when [period] elapses, the live session is kept.
  Future<void> tryReConnect(Duration period,
      {Iterable<String>? protocols}) async {
    _requestToken++;
    final outcome = await _reconnect.tryReConnect(period, protocols: protocols);
    if (outcome == ReconnectOutcome.failed &&
        _session == null &&
        _currentConnectionState != ZapClientState.online) {
      _shareConnectionState(ZapClientState.offline);
    }
  }

  @override
  Future<void> sendEvent(String eventName, dynamic payload,
      {Map<String, dynamic>? headers}) async {
    final data = {
      "eventName": eventName,
      "payload": payload,
      if (headers != null) "headers": headers,
    };
    try {
      final jsonString = json.encode(data);
      _session!.webSocketSink.add(jsonString);
    } catch (e) {
      throw Exception("sendEvent was called and ZapConsumer is not connected");
    }
  }

  // CallBack when ZapConsumer is connected
  void onConnected(EventCallback callback) {
    _eventBook.saveEvent(Event("connected", callback));
  }

  // CallBack when ZapConsumer is disconnected
  void onDisconnected(EventCallback callback) {
    _eventBook.saveEvent(Event("disconnected", callback));
  }

  // CallBack when ZapConsumer receives an event
  void onEvent(String eventName, EventCallback callback) {
    _eventBook.saveEvent(Event(eventName, callback));
  }

  void onAnyEvent(EventCallback callback) {
    _onAnyEvent = callback;
  }

  /// Callback when connection state has changed.
  ///
  /// [ZapClientState.connecting]
  ///
  /// [ZapClientState.online]
  ///
  /// [ZapClientState.offline]
  ///
  /// [ZapClientState.error]
  ///
  void onConnectionStateChanged(Function(ZapClientState state) callback) {
    _connectionListener = callback;
  }

  void _shareConnectionState(ZapClientState state) {
    _currentConnectionState = state;
    if (_connectionListener != null) {
      _connectionListener!(state);
    }
  }

  void _start(int sessionToken) {
    final stream = _session?.stream;
    if (stream == null) return;
    final eventInvoker = EventInvoker(_eventBook);
    log("Online", name: "Zap");
    Future.microtask(
      () {
        if (sessionToken != _sessionToken || _disconnectRequested) return;
        _shareConnectionState(ZapClientState.online);
        eventInvoker.invoke(EventData.fromEventName("connected"));
      },
    );

    _subscription = stream.listen(
      (data) {
        if (sessionToken != _sessionToken) return;
        try {
          final eventData = Validators.convertAndValidate(data);
          eventInvoker.invoke(eventData);
          _onAnyEvent?.call(eventData);
        } catch (e) {
          log("Invalid payload received", name: "Zap", error: e.toString());
        }
      },
      cancelOnError: true,
      onError: (error) {
        if (sessionToken != _sessionToken) return;
        final subscription = _subscription;
        _session = null;
        _subscription = null;
        subscription?.cancel();
        _shareConnectionState(ZapClientState.error);
        log("Error", name: "Zap", error: error.toString());
        if (!_disconnectRequested && sessionToken == _sessionToken) {
          _reconnect.sessionLost();
        }
      },
      onDone: () {
        if (sessionToken != _sessionToken) return;
        final subscription = _subscription;
        _session = null;
        _subscription = null;
        subscription?.cancel();
        _shareConnectionState(ZapClientState.offline);
        eventInvoker.invoke(EventData.fromEventName("disconnected"));
        log("Offline", name: "Zap");
        if (!_disconnectRequested && sessionToken == _sessionToken) {
          _reconnect.sessionLost();
        }
      },
    );
  }
}

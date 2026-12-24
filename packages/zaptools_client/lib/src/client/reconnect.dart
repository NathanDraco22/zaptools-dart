import 'dart:async';
import 'dart:developer';
import 'dart:math' as math;

/// Policy used by [ReconnectRunner] to schedule reconnection attempts.
///
/// Delays grow exponentially: `initialDelay * backoffFactor^attempt`, capped at
/// [maxDelay]. When [maxAttempts] is set, the runner stops after that many
/// consecutive failed attempts.
class ReconnectPolicy {
  const ReconnectPolicy({
    this.initialDelay = const Duration(seconds: 1),
    this.maxDelay = const Duration(seconds: 30),
    this.backoffFactor = 2.0,
    this.maxAttempts,
  })  : assert(backoffFactor >= 1),
        assert(maxAttempts == null || maxAttempts > 0);

  /// Delay before the first reconnection attempt.
  final Duration initialDelay;

  /// Maximum delay between attempts.
  final Duration maxDelay;

  /// Multiplier applied to the delay after each failed attempt.
  final double backoffFactor;

  /// Maximum number of consecutive attempts (`null` means unlimited).
  final int? maxAttempts;

  /// Computes the delay for the attempt at zero-based index [attempt].
  Duration delayForAttempt(int attempt) {
    if (attempt <= 0) return initialDelay;
    final initialMicros = initialDelay.inMicroseconds;
    final maxMicros = maxDelay.inMicroseconds;
    if (initialMicros <= 0 || maxMicros <= 0) return Duration.zero;

    final raw = initialMicros * math.pow(backoffFactor, attempt);
    if (raw.isInfinite || raw >= maxMicros) return maxDelay;
    return Duration(microseconds: raw.round());
  }
}

typedef ReconnectConnect = Future<void> Function({
  Iterable<String>? protocols,
});

/// Result of a manual [ReconnectRunner.tryReConnect] attempt.
enum ReconnectOutcome {
  /// The connection was established successfully.
  connected,

  /// The attempt ran and failed to connect.
  failed,

  /// The attempt was superseded or cancelled before completing.
  cancelled,
}

/// Shared auto-reconnection scheduler used by the Zaptools Dart clients.
class ReconnectRunner {
  ReconnectRunner({
    required ReconnectConnect connect,
    bool Function()? isConnected,
  })  : _connect = connect,
        _isConnected = isConnected;

  final ReconnectConnect _connect;
  final bool Function()? _isConnected;
  ReconnectPolicy _policy = const ReconnectPolicy();
  Iterable<String>? _protocols;

  bool _enabled = false;
  Timer? _timer;
  int _attempt = 0;
  int _generation = 0;
  int _attemptsInFlight = 0;
  int _activeAttempts = 0;
  int _manualAttempts = 0;
  int? _activeManualGeneration;

  /// Whether automatic reconnection is enabled.
  bool get isEnabled => _enabled;

  /// Whether a reconnection attempt (automatic or manual) is currently waiting
  /// for its delay or executing its connection callback.
  bool get isAttemptInFlight => _attemptsInFlight > 0 || _manualAttempts > 0;

  /// Current reconnection policy.
  ReconnectPolicy get policy => _policy;

  /// Enables automatic reconnection.
  ///
  /// If a retry timer is pending, it is rescheduled with the new policy. If an
  /// automatic attempt is already in flight, it is left to finish (and, on
  /// failure, reschedule with the new policy) instead of being invalidated.
  /// Otherwise only the configuration is updated, so a manual
  /// [tryReConnect] waiting for its delay is not cancelled.
  void enable({
    ReconnectPolicy policy = const ReconnectPolicy(),
    Iterable<String>? protocols,
  }) {
    _policy = policy;
    if (protocols != null) _protocols = protocols;
    _enabled = true;
    _attempt = 0;
    if (_activeAttempts > 0) {
      return;
    }
    if (_timer != null) {
      _cancelTimer();
      _scheduleNext();
    }
  }

  /// Disables automatic reconnection and cancels any pending attempt.
  void disable() {
    _enabled = false;
    _generation++;
    _activeAttempts = 0;
    _activeManualGeneration = null;
    _cancelTimer();
    _attempt = 0;
  }

  /// Remembers the protocols used by the last connection attempt.
  void rememberProtocols(Iterable<String>? protocols) {
    if (protocols != null) _protocols = protocols;
  }

  /// Marks a connection as established, resetting the backoff state.
  void sessionEstablished() {
    _cancelTimer();
    _attempt = 0;
  }

  /// Cancels any pending reconnection attempt (manual disconnect/connect).
  void cancelPending() {
    _generation++;
    _activeAttempts = 0;
    _activeManualGeneration = null;
    _cancelTimer();
    _attempt = 0;
  }

  /// Resumes automatic reconnection if it is enabled and no automatic attempt
  /// or timer is currently active.
  void resumeIfEnabled() {
    if (!_enabled) return;
    if (_timer != null || _activeAttempts > 0) return;
    _scheduleNext();
  }

  /// Schedules a reconnection attempt after an unexpected connection loss.
  ///
  /// Losses are ignored while a manual [tryReConnect] attempt is active for
  /// the current generation (the manual attempt either reconnects or schedules
  /// automatic retries if it genuinely fails), and while an automatic retry is
  /// already pending or in flight.
  void sessionLost() {
    if (!_enabled) return;
    if (_activeManualGeneration == _generation) return;
    if (_timer != null || _activeAttempts > 0) return;
    _scheduleNext();
  }

  /// Waits [period] and performs a single reconnection attempt.
  ///
  /// Cancels any pending automatic reconnection and invalidates automatic
  /// attempts that are currently in flight, while keeping automatic
  /// reconnection enabled. While the manual attempt is waiting or connecting,
  /// unexpected session losses are absorbed by it and do not schedule a
  /// parallel automatic attempt. If the optional `isConnected` callback reports
  /// a live session when [period] elapses, the attempt succeeds without
  /// invoking the connect callback, leaving that session untouched. If the
  /// attempt genuinely fails and automatic reconnection is enabled, the
  /// automatic retry timer is rescheduled.
  Future<ReconnectOutcome> tryReConnect(
    Duration period, {
    Iterable<String>? protocols,
  }) async {
    cancelPending();
    final generation = _generation;
    _manualAttempts++;
    _activeManualGeneration = generation;
    try {
      await Future<void>.delayed(period);
      if (generation != _generation) return ReconnectOutcome.cancelled;
      if (_isConnected?.call() ?? false) {
        return ReconnectOutcome.connected;
      }
      try {
        await _connect(protocols: protocols ?? _protocols);
        if (generation != _generation) return ReconnectOutcome.cancelled;
        return ReconnectOutcome.connected;
      } catch (e) {
        if (generation != _generation) return ReconnectOutcome.cancelled;
        log('Unable to reconnect', name: 'Zap', error: e.toString());
        resumeIfEnabled();
        return ReconnectOutcome.failed;
      }
    } finally {
      _manualAttempts--;
      if (_activeManualGeneration == generation) {
        _activeManualGeneration = null;
      }
    }
  }

  void _cancelTimer() {
    _timer?.cancel();
    _timer = null;
  }

  void _scheduleNext() {
    if (!_enabled) return;
    _cancelTimer();
    final maxAttempts = _policy.maxAttempts;
    if (maxAttempts != null && _attempt >= maxAttempts) {
      log(
        'Auto reconnect stopped after $_attempt attempts',
        name: 'Zap',
      );
      return;
    }
    final delay = _policy.delayForAttempt(_attempt);
    final generation = _generation;
    log(
      'Scheduling reconnect attempt ${_attempt + 1} in ${delay.inMilliseconds} ms',
      name: 'Zap',
    );
    _timer = Timer(delay, () => _runReconnectAttempt(generation));
  }

  Future<void> _runReconnectAttempt(int generation) async {
    _timer = null;
    if (!_enabled || generation != _generation) return;
    _attempt++;
    _attemptsInFlight++;
    _activeAttempts++;
    var succeeded = false;
    Object? error;
    try {
      await _connect(protocols: _protocols);
      succeeded = true;
    } catch (e) {
      error = e;
    } finally {
      _attemptsInFlight--;
      if (generation == _generation) {
        _activeAttempts--;
      }
    }
    if (!_enabled || generation != _generation) return;
    if (succeeded) return;
    log(
      'Reconnect attempt $_attempt failed',
      name: 'Zap',
      error: error.toString(),
    );
    _scheduleNext();
  }
}

import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zaptools_client/zaptools_client.dart';

class _TestWebSocketServer {
  _TestWebSocketServer._(this._server) {
    _server.listen(_handleRequest);
  }

  static Future<_TestWebSocketServer> start() async {
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return _TestWebSocketServer._(httpServer);
  }

  final HttpServer _server;
  final List<WebSocket> _clients = [];
  final StreamController<WebSocket> _connectionsController =
      StreamController<WebSocket>.broadcast(sync: true);
  final StreamController<void> _upgradeRequestsController =
      StreamController<void>.broadcast(sync: true);

  /// When set, websocket upgrades wait for this completer to complete before
  /// performing the handshake.
  Completer<void>? upgradeGate;

  /// Number of upcoming upgrade requests that should be rejected with a 503.
  int failNextUpgrades = 0;

  int _acceptedConnections = 0;
  int _upgradeRequests = 0;

  int get acceptedConnections => _acceptedConnections;

  int get upgradeRequests => _upgradeRequests;

  Uri get url => Uri.parse('ws://127.0.0.1:${_server.port}/');

  int get connectedClientCount => _clients.length;

  Future<WebSocket> nextConnection() => _connectionsController.stream.first;

  Future<void> nextUpgradeRequest() => _upgradeRequestsController.stream.first;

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
    socket.listen(
      (_) {},
      onDone: () {
        _clients.remove(socket);
      },
      onError: (Object _) {
        _clients.remove(socket);
      },
    );
    _connectionsController.add(socket);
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
    await _connectionsController.close();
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
  late _TestWebSocketServer server;
  final consumers = <ZapConsumer>[];

  ZapConsumer createConsumer() {
    final consumer = ZapConsumer(server.url);
    consumers.add(consumer);
    return consumer;
  }

  setUp(() async {
    server = await _TestWebSocketServer.start();
  });

  tearDown(() async {
    for (final consumer in consumers) {
      try {
        await consumer.disconnect();
      } catch (_) {}
    }
    consumers.clear();
    await server.close();
  });

  test('auto reconnect reconnects after server drop and keeps callbacks',
      () async {
    final consumer = createConsumer();
    var connectedCount = 0;
    final states = <ZapClientState>[];
    consumer.onConnected((_) => connectedCount++);
    consumer.onConnectionStateChanged(states.add);

    consumer.enableAutoReconnect(
      policy: const ReconnectPolicy(
        initialDelay: Duration(milliseconds: 20),
        maxDelay: Duration(milliseconds: 50),
        backoffFactor: 2,
      ),
    );
    expect(consumer.isAutoReconnectEnabled, isTrue);

    final firstConnection = server.nextConnection();
    await consumer.connect();
    final firstSocket = await firstConnection;
    await _waitFor(
      () =>
          connectedCount == 1 &&
          consumer.currentConnectionState == ZapClientState.online,
      reason: 'initial connection',
    );

    final secondConnection = server.nextConnection();
    await firstSocket.close();
    final secondSocket =
        await secondConnection.timeout(const Duration(seconds: 2));
    expect(secondSocket, isNot(same(firstSocket)));

    await _waitFor(
      () =>
          connectedCount >= 2 &&
          consumer.currentConnectionState == ZapClientState.online,
      reason: 'automatic reconnection',
    );
    expect(consumer.isConnected, isTrue);
    expect(states, contains(ZapClientState.offline));
    expect(states, contains(ZapClientState.online));
  });

  test('manual disconnect cancels automatic reconnection', () async {
    final consumer = createConsumer();
    var connectedCount = 0;
    consumer.onConnected((_) => connectedCount++);

    final firstConnection = server.nextConnection();
    await consumer.connect();
    await firstConnection;
    await _waitFor(() => connectedCount == 1, reason: 'initial connection');

    consumer.enableAutoReconnect(
      policy: const ReconnectPolicy(
        initialDelay: Duration(milliseconds: 20),
        maxDelay: Duration(milliseconds: 40),
      ),
    );
    await consumer.disconnect();
    await _waitFor(
      () => server.connectedClientCount == 0,
      reason: 'server socket cleanup',
    );

    await Future<void>.delayed(const Duration(milliseconds: 140));
    expect(server.connectedClientCount, 0);
    expect(connectedCount, 1);
    expect(consumer.currentConnectionState, ZapClientState.offline);
  });

  test('disableAutoReconnect stops automatic reconnection', () async {
    final consumer = createConsumer();
    var connectedCount = 0;
    consumer.onConnected((_) => connectedCount++);

    final firstConnection = server.nextConnection();
    await consumer.connect();
    final firstSocket = await firstConnection;
    await _waitFor(() => connectedCount == 1, reason: 'initial connection');

    consumer.enableAutoReconnect(
      policy: const ReconnectPolicy(
        initialDelay: Duration(milliseconds: 10),
        maxDelay: Duration(milliseconds: 20),
      ),
    );
    consumer.disableAutoReconnect();
    expect(consumer.isAutoReconnectEnabled, isFalse);

    await firstSocket.close();
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(server.connectedClientCount, 0);
    expect(connectedCount, 1);
    expect(consumer.currentConnectionState, ZapClientState.offline);
  });

  test('tryReConnect reconnects manually after a disconnect', () async {
    final consumer = createConsumer();
    var connectedCount = 0;
    consumer.onConnected((_) => connectedCount++);

    final firstConnection = server.nextConnection();
    await consumer.connect();
    await firstConnection;
    await _waitFor(() => connectedCount == 1, reason: 'initial connection');

    await consumer.disconnect();
    await _waitFor(
      () => server.connectedClientCount == 0,
      reason: 'server socket cleanup',
    );

    final secondConnection = server.nextConnection();
    await consumer.tryReConnect(const Duration(milliseconds: 10));
    final secondSocket =
        await secondConnection.timeout(const Duration(seconds: 2));
    expect(secondSocket, isNotNull);

    await _waitFor(
      () =>
          connectedCount >= 2 &&
          consumer.currentConnectionState == ZapClientState.online,
      reason: 'manual reconnection',
    );
    expect(consumer.isConnected, isTrue);
  });

  test('disconnect cancels an in-flight automatic reconnect attempt', () async {
    final consumer = createConsumer();
    var connectedCount = 0;
    consumer.onConnected((_) => connectedCount++);

    final firstConnection = server.nextConnection();
    await consumer.connect();
    final firstSocket = await firstConnection;
    await _waitFor(
      () => connectedCount == 1 && consumer.isConnected,
      reason: 'initial connection',
    );

    consumer.enableAutoReconnect(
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

    await consumer.disconnect();
    gate.complete();
    server.upgradeGate = null;

    await _waitFor(
      () => server.connectedClientCount == 0,
      reason: 'discarded handshake socket cleanup',
    );
    await Future<void>.delayed(const Duration(milliseconds: 60));

    expect(consumer.isConnected, isFalse);
    expect(consumer.currentConnectionState, ZapClientState.offline);
    expect(server.connectedClientCount, 0);
    expect(connectedCount, 1);
  });

  test('old session events do not affect a newer session', () async {
    final consumer = createConsumer();
    var connectedCount = 0;
    var disconnectedCount = 0;
    consumer.onConnected((_) => connectedCount++);
    consumer.onDisconnected((_) => disconnectedCount++);

    final firstConnection = server.nextConnection();
    await consumer.connect();
    final firstSocket = await firstConnection;
    await _waitFor(
      () => connectedCount == 1 && consumer.isConnected,
      reason: 'initial connection',
    );

    final secondConnection = server.nextConnection();
    await consumer.connect();
    final secondSocket =
        await secondConnection.timeout(const Duration(seconds: 2));
    expect(secondSocket, isNot(same(firstSocket)));

    await _waitFor(
      () => connectedCount == 2 && consumer.isConnected,
      reason: 'second connection',
    );
    await _waitFor(
      () => server.connectedClientCount == 1,
      reason: 'previous socket cleanup',
    );
    await Future<void>.delayed(const Duration(milliseconds: 60));

    expect(disconnectedCount, 0);
    expect(consumer.currentConnectionState, ZapClientState.online);
    expect(consumer.isConnected, isTrue);
    expect(server.connectedClientCount, 1);
  });

  test('tryReConnect cancels a pending automatic reconnect timer', () async {
    final consumer = createConsumer();
    var connectedCount = 0;
    consumer.onConnected((_) => connectedCount++);
    final disconnected = Completer<void>();
    consumer.onDisconnected((_) {
      if (!disconnected.isCompleted) disconnected.complete();
    });

    final firstConnection = server.nextConnection();
    await consumer.connect();
    final firstSocket = await firstConnection;
    await _waitFor(
      () => connectedCount == 1 && consumer.isConnected,
      reason: 'initial connection',
    );

    consumer.enableAutoReconnect(
      policy: const ReconnectPolicy(
        initialDelay: Duration(milliseconds: 400),
        maxDelay: Duration(milliseconds: 400),
      ),
    );

    final secondConnection = server.nextConnection();
    await firstSocket.close();
    await disconnected.future.timeout(const Duration(seconds: 2));

    await consumer.tryReConnect(const Duration(milliseconds: 10));
    final secondSocket =
        await secondConnection.timeout(const Duration(seconds: 2));
    expect(secondSocket, isNot(same(firstSocket)));
    await _waitFor(
      () => connectedCount >= 2 && consumer.isConnected,
      reason: 'manual reconnection',
    );

    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(server.connectedClientCount, 1);
    expect(server.acceptedConnections, 2);
    expect(consumer.isConnected, isTrue);
  });

  test('superseded tryReConnect does not mark a newer session offline',
      () async {
    final consumer = createConsumer();
    final states = <ZapClientState>[];
    var connectedCount = 0;
    consumer.onConnectionStateChanged(states.add);
    consumer.onConnected((_) => connectedCount++);

    final pending = consumer.tryReConnect(const Duration(milliseconds: 200));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final connection = server.nextConnection();
    await consumer.connect();
    final socket = await connection.timeout(const Duration(seconds: 2));
    expect(socket, isNotNull);
    await _waitFor(
      () => connectedCount == 1 && consumer.isConnected,
      reason: 'new manual connection',
    );

    await pending.timeout(const Duration(seconds: 2));
    expect(consumer.currentConnectionState, ZapClientState.online);
    expect(consumer.isConnected, isTrue);
    expect(states.last, ZapClientState.online);
  });

  test('overlapping tryReConnect attempts keep the successful session online',
      () async {
    final consumer = createConsumer();
    final states = <ZapClientState>[];
    consumer.onConnectionStateChanged(states.add);

    final longAttempt =
        consumer.tryReConnect(const Duration(milliseconds: 200));
    await Future<void>.delayed(const Duration(milliseconds: 10));

    final connection = server.nextConnection();
    final shortAttempt =
        consumer.tryReConnect(const Duration(milliseconds: 10));
    await shortAttempt;
    await connection.timeout(const Duration(seconds: 2));
    await _waitFor(
      () => consumer.isConnected,
      reason: 'short attempt online',
    );
    final onlineIndex = states.lastIndexOf(ZapClientState.online);
    expect(onlineIndex, isNot(-1));

    await longAttempt.timeout(const Duration(seconds: 2));
    expect(consumer.currentConnectionState, ZapClientState.online);
    expect(consumer.isConnected, isTrue);
    expect(
      states.sublist(onlineIndex),
      isNot(contains(ZapClientState.offline)),
    );
  });

  test('tryReConnect while online keeps the session and auto reconnect works',
      () async {
    final consumer = createConsumer();
    var connectedCount = 0;
    var disconnectedCount = 0;
    consumer.onConnected((_) => connectedCount++);
    consumer.onDisconnected((_) => disconnectedCount++);

    final firstConnection = server.nextConnection();
    await consumer.connect();
    final firstSocket = await firstConnection;
    await _waitFor(
      () => connectedCount == 1 && consumer.isConnected,
      reason: 'initial connection',
    );

    consumer.enableAutoReconnect(
      policy: const ReconnectPolicy(
        initialDelay: Duration(milliseconds: 20),
        maxDelay: Duration(milliseconds: 20),
      ),
    );

    await consumer.tryReConnect(const Duration(milliseconds: 10));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(consumer.isConnected, isTrue);
    expect(server.acceptedConnections, 1);
    expect(server.connectedClientCount, 1);
    expect(disconnectedCount, 0);
    expect(connectedCount, 1);

    final secondConnection = server.nextConnection();
    await firstSocket.close();
    final secondSocket =
        await secondConnection.timeout(const Duration(seconds: 2));
    expect(secondSocket, isNot(same(firstSocket)));
    await _waitFor(
      () => consumer.isConnected && connectedCount == 2,
      reason: 'automatic reconnect after later drop',
    );
    expect(disconnectedCount, 1);
  });

  test('failed tryReConnect resumes automatic reconnection when enabled',
      () async {
    final consumer = createConsumer();
    var connectedCount = 0;
    consumer.onConnected((_) => connectedCount++);

    consumer.enableAutoReconnect(
      policy: const ReconnectPolicy(
        initialDelay: Duration(milliseconds: 20),
        maxDelay: Duration(milliseconds: 20),
        maxAttempts: 3,
      ),
    );
    server.failNextUpgrades = 1;

    final retryConnection = server.nextConnection();
    await consumer.tryReConnect(const Duration(milliseconds: 5));
    expect(server.upgradeRequests, 1);

    final socket = await retryConnection.timeout(const Duration(seconds: 2));
    expect(socket, isNotNull);
    await _waitFor(
      () => connectedCount == 1 && consumer.isConnected,
      reason: 'automatic retry after failed manual attempt',
    );
    expect(server.upgradeRequests, 2);
  });

  test('enableAutoReconnect during a failing attempt reschedules retry',
      () async {
    final consumer = createConsumer();
    var connectedCount = 0;
    consumer.onConnected((_) => connectedCount++);

    final firstConnection = server.nextConnection();
    await consumer.connect();
    final firstSocket = await firstConnection;
    await _waitFor(
      () => connectedCount == 1 && consumer.isConnected,
      reason: 'initial connection',
    );

    consumer.enableAutoReconnect(
      policy: const ReconnectPolicy(
        initialDelay: Duration(milliseconds: 5),
        maxDelay: Duration(milliseconds: 5),
      ),
    );

    final gate = Completer<void>();
    server.upgradeGate = gate;
    server.failNextUpgrades = 1;
    final attemptStarted = server.nextUpgradeRequest();
    await firstSocket.close();
    await attemptStarted.timeout(const Duration(seconds: 2));

    consumer.enableAutoReconnect(
      policy: const ReconnectPolicy(
        initialDelay: Duration(milliseconds: 10),
        maxDelay: Duration(milliseconds: 10),
      ),
    );

    final retryConnection = server.nextConnection();
    gate.complete();
    server.upgradeGate = null;

    final socket = await retryConnection.timeout(const Duration(seconds: 2));
    expect(socket, isNotNull);
    await _waitFor(
      () => connectedCount >= 2 && consumer.isConnected,
      reason: 'automatic retry after enable during in-flight attempt',
    );
    expect(server.upgradeRequests, 3);
    expect(server.acceptedConnections, 2);
  });

  test('failed connect during an in-flight automatic attempt resumes retries',
      () async {
    final consumer = createConsumer();
    var connectedCount = 0;
    consumer.onConnected((_) => connectedCount++);

    final firstConnection = server.nextConnection();
    await consumer.connect();
    final firstSocket = await firstConnection;
    await _waitFor(
      () => connectedCount == 1 && consumer.isConnected,
      reason: 'initial connection',
    );

    consumer.enableAutoReconnect(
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
    final connectFuture = consumer.connect();
    final connectExpectation = expectLater(connectFuture, throwsException);
    await manualAttemptStarted.timeout(const Duration(seconds: 2));

    server.failNextUpgrades = 2;
    final retryConnection = server.nextConnection();
    gate.complete();
    server.upgradeGate = null;

    await connectExpectation.timeout(const Duration(seconds: 2));
    final socket = await retryConnection.timeout(const Duration(seconds: 2));
    expect(socket, isNotNull);
    await _waitFor(
      () => connectedCount >= 2 && consumer.isConnected,
      reason: 'automatic retry after failed manual connect',
    );
    expect(server.upgradeRequests, 4);
  });
}

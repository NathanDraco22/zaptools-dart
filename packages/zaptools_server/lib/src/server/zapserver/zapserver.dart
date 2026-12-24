import 'dart:async';
import 'dart:io';
import 'dart:developer';

import 'package:zaptools_server/src/shared/event_tools.dart';

import '../../notifications/notification_channel.dart';
import '../../shared/helper.dart';
import '../tools/event_context.dart';
import '../tools/event_register_mixin.dart';
import '../tools/event_tools.dart';
import '../tools/id_controller.dart';
import '../websocket_connection.dart';

class ZapServer with ZapServerRegister {
  final dynamic address;
  final int port;
  final String path;
  final bool shared;
  final int backlog;
  final NotificationChannel? notificationChannel;

  late EventCaller _eventCaller;
  HttpServer? _server;

  ZapServer({
    this.address = '0.0.0.0',
    this.port = 8000,
    this.path = "/",
    this.shared = true,
    this.backlog = 0,
    this.notificationChannel,
  }) {
    _eventCaller = EventCaller(eventBook);
  }

  Future<HttpServer> start() async {
    final server = await HttpServer.bind(
      address,
      port,
      backlog: backlog,
      shared: shared,
    );

    server.listen((HttpRequest req) async {
      if (req.uri.path == path && WebSocketTransformer.isUpgradeRequest(req)) {
        _connectionUpgrade(req);
        return;
      }
      final response = req.response;
      response.statusCode = 400;
      await response.close();
      return;
    });
    _server = server;
    log("Server Started", name: "ZapServer");
    return server;
  }

  Future<void> close() async {
    if (_server != null) return;
    await _server!.close();
  }

  Future<void> _connectionUpgrade(HttpRequest req) async {
    final webSocket = await WebSocketTransformer.upgrade(req);
    log("Websocket Upgraded", name: "ZapServer");
    final idController = DefaultIDStrategy();
    final id = idController.eval(req.uri.queryParameters['id']);
    final conn = WebSocketConnection.io(id, webSocket);
    log("Websocket Connected", name: "ZapServer");
    final channel = notificationChannel;
    if (channel != null) {
      channel.addConnection(conn);
      _triggerChannelEvent(EventData("connected", {}, {}), conn);
    }
    final connectedData = EventData("connected", {}, {});
    _triggerUserEvent(connectedData, conn);

    late StreamSubscription subscription;
    subscription = webSocket.listen(
      (onData) => _handleData(onData, conn),
      onDone: () {
        channel?.removeConnection(conn);
        final disconnectedData = EventData("disconnected", {}, {});
        _triggerUserEvent(disconnectedData, conn, notifyError: false);
        subscription.cancel();
      },
      onError: (Object error, StackTrace stackTrace) {
        channel?.removeConnection(conn);
        log(
          "Websocket error",
          name: "ZapServer",
          error: error,
          stackTrace: stackTrace,
        );
      },
    );
  }

  void _handleData(dynamic onData, WebSocketConnection connection) {
    final EventData eventData;
    try {
      eventData = Validators.convertAndValidate(onData);
    } catch (e) {
      log("Invalid payload received", name: "ZapServer", error: e.toString());
      return;
    }

    final channel = notificationChannel;
    if (channel != null &&
        (eventData.name == subscribeEvent ||
            eventData.name == unsubscribeEvent)) {
      // Notification subscription events belong exclusively to the channel's
      // internal event book and are never exposed to application handlers.
      _triggerChannelEvent(eventData, connection);
      return;
    }

    final handled = _triggerUserEvent(eventData, connection);

    // Regular events are also forwarded to the notification channel's event
    // book so its internal handlers ("connected"/"error") remain reachable.
    // When the application handler failed, the notification error status was
    // already emitted, so the event is not dispatched twice.
    if (channel != null && handled) {
      _triggerChannelEvent(eventData, connection);
    }
  }

  bool _triggerUserEvent(
    EventData eventData,
    WebSocketConnection connection, {
    bool notifyError = true,
  }) {
    final context = EventContext(eventData, connection);
    try {
      _eventCaller.triggerEvent(context);
      return true;
    } catch (e, stackTrace) {
      log(
        "Error handling event '${eventData.name}'",
        name: "ZapServer",
        error: e.toString(),
        stackTrace: stackTrace,
      );
      if (notifyError && notificationChannel != null) {
        _triggerChannelEvent(
          EventData(
            "error",
            'An error occurred in the event "${eventData.name}" \n $e',
            {},
          ),
          connection,
        );
      }
      return false;
    }
  }

  void _triggerChannelEvent(
    EventData eventData,
    WebSocketConnection connection,
  ) {
    final channel = notificationChannel;
    if (channel == null) return;
    try {
      EventCaller(channel.eventBook)
          .triggerEvent(EventContext(eventData, connection));
    } catch (e, stackTrace) {
      log(
        "Error handling notification event '${eventData.name}'",
        name: "ZapServer",
        error: e.toString(),
        stackTrace: stackTrace,
      );
    }
  }
}

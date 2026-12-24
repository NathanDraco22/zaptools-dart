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
        await _connectionUpgrade(req);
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
    if (_server == null) return;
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
      await _triggerChannelEvent(EventData("connected", {}, {}), conn);
    }
    final connectedData = EventData("connected", {}, {});
    await _triggerUserEvent(connectedData, conn);

    Future<void> pending = Future<void>.value();
    void enqueue(Future<void> Function() action) {
      pending = pending.then((_) => action()).catchError(
        (Object error, StackTrace stackTrace) {
          log(
            "Error processing websocket message",
            name: "ZapServer",
            error: error.toString(),
            stackTrace: stackTrace,
          );
        },
      );
    }

    late StreamSubscription subscription;
    subscription = webSocket.listen(
      (onData) => enqueue(() => _handleData(onData, conn)),
      onDone: () {
        enqueue(() async {
          channel?.removeConnection(conn);
          final disconnectedData = EventData("disconnected", {}, {});
          await _triggerUserEvent(disconnectedData, conn, notifyError: false);
          await subscription.cancel();
        });
      },
      onError: (Object error, StackTrace stackTrace) {
        enqueue(() async {
          channel?.removeConnection(conn);
          log(
            "Websocket error",
            name: "ZapServer",
            error: error,
            stackTrace: stackTrace,
          );
        });
      },
    );
  }

  Future<void> _handleData(
    dynamic onData,
    WebSocketConnection connection,
  ) async {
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
      await _triggerChannelEvent(eventData, connection);
      return;
    }

    final handled = await _triggerUserEvent(eventData, connection);

    // Regular events are also forwarded to the notification channel's event
    // book so its internal handlers ("connected"/"error") remain reachable.
    // When the application handler failed, the notification error status was
    // already emitted, so the event is not dispatched twice.
    if (channel != null && handled) {
      await _triggerChannelEvent(eventData, connection);
    }
  }

  Future<bool> _triggerUserEvent(
    EventData eventData,
    WebSocketConnection connection, {
    bool notifyError = true,
  }) async {
    final context = EventContext(eventData, connection);
    try {
      await _eventCaller.triggerEvent(context);
      return true;
    } catch (e, stackTrace) {
      log(
        "Error handling event '${eventData.name}'",
        name: "ZapServer",
        error: e.toString(),
        stackTrace: stackTrace,
      );
      if (notifyError) {
        final detail =
            'An error occurred in the event "${eventData.name}" \n $e';
        if (notificationChannel != null) {
          await _triggerChannelEvent(
            EventData("error", detail, {}),
            connection,
          );
        }
        await _triggerUserEvent(
          EventData("error", detail, {}),
          connection,
          notifyError: false,
        );
      }
      return false;
    }
  }

  Future<void> _triggerChannelEvent(
    EventData eventData,
    WebSocketConnection connection,
  ) async {
    final channel = notificationChannel;
    if (channel == null) return;
    try {
      await EventCaller(channel.eventBook)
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

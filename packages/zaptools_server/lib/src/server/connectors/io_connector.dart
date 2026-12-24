import 'dart:async';
import 'dart:developer';
import 'dart:io';
import 'package:zaptools_server/src/server/tools/id_controller.dart';
import '../adapter/adapters.dart';
import '../tools/event_processor.dart';
import '../tools/event_register.dart';
import '../tools/event_tools.dart';
import '../websocket_connection.dart';

class IOConnector {
  IOConnector(this.request, this.eventRegister,
      {this.idStrategy = const DefaultIDStrategy()});

  final HttpRequest request;
  final EventRegister eventRegister;
  final ZapIdStrategy idStrategy;

  StreamSubscription? subscription;

  Future<void> start() async {
    final websocket = await WebSocketTransformer.upgrade(request);
    final adapter = IOadapter(websocket);
    final eventCaller = EventCaller(eventRegister.eventBook);
    final id = idStrategy.eval();
    final wsConn = WebSocketConnection(id, adapter);
    final proccesor = EventProcessor(eventCaller, wsConn);

    Future<void> pending = Future<void>.value();
    void enqueue(Future<void> Function() action) {
      pending = pending.then((_) => action()).catchError(
        (Object error, StackTrace stackTrace) {
          log(
            'Error handling event',
            name: 'IOConnector',
            error: error.toString(),
            stackTrace: stackTrace,
          );
        },
      );
    }

    try {
      await proccesor.notifyConnected();
    } catch (e, stackTrace) {
      log(
        'Error handling connected event',
        name: 'IOConnector',
        error: e.toString(),
        stackTrace: stackTrace,
      );
    }
    subscription = websocket.listen(
      (data) => enqueue(() => proccesor.interceptRawData(data)),
      onDone: () {
        enqueue(proccesor.notifyDisconnected);
        subscription?.cancel();
      },
    );
  }

  void close() {
    subscription?.cancel();
  }
}

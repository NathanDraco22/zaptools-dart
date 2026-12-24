import '../../shared/event_tools.dart';
import '../../shared/helper.dart';
import 'event_context.dart';
import 'event_tools.dart';
import '../websocket_connection.dart';

class EventProcessor {
  EventCaller eventCaller;
  WebSocketConnection webSocketConnection;

  EventProcessor(this.eventCaller, this.webSocketConnection);

  Future<void> notifyConnected() async {
    final connectedKey = "connected";
    final eventData = EventData(connectedKey, {}, {});
    final ctx = EventContext(eventData, webSocketConnection);
    await eventCaller.triggerEvent(ctx);
  }

  Future<void> notifyDisconnected() async {
    final connectedKey = "disconnected";
    final eventData = EventData(connectedKey, {}, {});
    final ctx = EventContext(eventData, webSocketConnection);
    await eventCaller.triggerEvent(ctx);
  }

  Future<void> notifyError() async {
    final connectedKey = "error";
    final eventData = EventData(connectedKey, {}, {});
    final ctx = EventContext(eventData, webSocketConnection);
    await eventCaller.triggerEvent(ctx);
  }

  Future<void> interceptRawData(dynamic data) async {
    final eventData = Validators.convertAndValidate(data);
    await interceptEventData(eventData);
  }

  Future<void> interceptEventData(EventData eventData) async {
    final ctx = EventContext(eventData, webSocketConnection);
    await eventCaller.triggerEvent(ctx);
  }
}

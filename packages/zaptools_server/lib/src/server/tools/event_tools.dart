import 'event_context.dart';

/// Callback invoked for an application event.
///
/// Synchronous and asynchronous handlers are both supported; if the callback
/// returns a [Future], [EventCaller.triggerEvent] awaits it so errors thrown
/// asynchronously are captured by the caller.
typedef ContextCallBack = void Function(EventContext context);

class ServerEvent {
  String name;
  ContextCallBack callback;
  ServerEvent(this.name, this.callback);
}

class ServerEventBook {
  final Map<String, ServerEvent> eventRecords = {};

  ServerEventBook();

  void saveEvent(ServerEvent event) => eventRecords[event.name] = event;

  ServerEvent? getEvent(String eventName) => eventRecords[eventName];
}

class EventCaller {
  ServerEventBook eventBook;

  EventCaller(this.eventBook);

  Future<void> triggerEvent(EventContext context) async {
    final event = eventBook.getEvent(context.eventData.name);
    if (event == null) return;
    final dynamic result = Function.apply(event.callback, [context]);
    if (result is Future) {
      await result;
    }
  }
}

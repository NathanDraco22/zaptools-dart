# Zaptools
A toolkit for Event-Driven websocket management

## Getting started

Zaptools provides tools for building event-driven websocket integration. It is built on top websocket.

## Usage

```dart
  final app = ZapServer();

  app.onConnected((context) {
    // when a new client joined
    print("client connected");
  });

  app.onDisconnected((context) {
    // when a client left
    print("client disconnected!");
  });

  app.onEvent("myEvent", (context) {
    // When the event "myEvent" is received
    print("fire!");
   });

  final server = await app.start();
  print("listen on -> ${server.port}");
```

### Integrating with other frameworks

Zaptools can integrate with other frameworks that exposes the `HttpRequest` object from the `dart:io` library, like Alfred framework.

[**Alfred**](https://github.com/rknell/alfred)
```dart
  final app = Alfred();

  final reg = EventRegister();

  reg.onConnected((contexts) {
    // when a new client joined
    print("client connected");
  });

  reg.onDisconnected((context) {
    // when a client left
    print("client disconnected!");
  });

  reg.onEvent("myEvent", (context) {
    // When a event the event "myEvent" is received
    print("fire!");
   });

  app.get("/ws", (HttpRequest req, HttpResponse res) {
    final connector = IOConnector(req, reg);
    connector.start();
  });
```
[Alfred](https://github.com/rknell/alfred) is a great framework to make server side apps with dart.

`EventRegister` has responsability to create events.
`IOConnecter` connect the `HttpRequest` with the `EventRegister` instance and upgrade the connection to websocket.

It planning to add Shelf and Frog support in the future.

**EventContext**

The `EventContext` object has the information about the current event, the `EventData` and the `WebSocketConnection` it is invoking the event.

```dart
    context.connection; // WebSocketConnection
    context.eventName; // name of the event
    context.payload; // payload of this event invoking
    context.headers; // headers of this event invoking
```

`connection` property is a instance of `WebSocketConnection` it has an `id` and is able to `send` and `close` the connection with the client.
```dart
    context.connection.id; //connection identifier
    context.connection.send("eventName", "payload"); // send to client
    context.connection.close(); // close the connection
```
> Executing `send` or `close` method in `onDisconnected` event it will throw an `Unhandled Error`

## Server-side notifications

`NotificationChannel` implements the Zaptools notification protocol on the server. Every registered connection receives notifications sent to the `*all*` channel (the default when a channel is `null`, empty or whitespace-only). Concrete channels are created dynamically when a client subscribes to them. The notification handlers live in their own `ServerEventBook`, isolated from the application's `EventRegister`.

```dart
import 'package:zaptools_server/zaptools_server.dart';

final notifications = NotificationChannel();
final app = ZapServer(
  port: 8000,
  path: '/notifications',
  notificationChannel: notifications,
);

app.onConnected((context) {
  print('client connected: ${context.connection.id}');
});

final server = await app.start();

// Broadcast to every registered connection.
notifications.notify('*all*', 'Server is up');

// Send only to connections subscribed to "news". Returns the number of
// successful deliveries; an unknown channel returns 0 and is not created.
final sent = notifications.notify(
  'news',
  {'title': 'Hello'},
  headers: {'priority': 'high'},
);
```

When `notificationChannel` is passed, `ZapServer` automatically registers each connection in the channel, removes it on disconnect and handles the reserved subscription events. Normal events are still dispatched to `app.onEvent(...)` handlers, which can respond through `NotificationChannel.notify(...)`:

```dart
app.onEvent('chat', (context) {
  notifications.notify(
    'news',
    {'echo': context.payload['text']},
    headers: {'reply': '1'},
  );
});
```

It also accepts an optional connection id from the `?id=` query parameter, so clients can connect to `ws://localhost:8000/notifications?id=my-connection`. If you omit `notificationChannel`, `ZapServer` behaves exactly as before.

`NotificationChannel` connections are keyed by id. Registering a new connection with an id that is still registered replaces the old instance and clears the old subscriptions so the new connection does not inherit them; late cleanup or stale `subscribe`/`unsubscribe`/`removeConnection` calls from a replaced connection are ignored and do not replace the active connection, remove its subscriptions, or affect deliveries.

`dart:io` based frameworks can use `IONotificationConnector` instead of `IOConnector`. Pass an optional `EventRegister` to handle normal events sent over the notification websocket, while the notification channel keeps handling subscriptions and internal status events:

```dart
final notifications = NotificationChannel();
final register = EventRegister();

register.onEvent('chat', (context) {
  final text = context.payload['text'];
  final trace = context.headers['trace'];
  notifications.notify('news', {'echo': text}, headers: {'trace': trace});
});

Future<void> handleNotifications(HttpRequest request) async {
  final connector = IONotificationConnector(
    request,
    notifications,
    eventRegister: register,
  );
  await connector.start();
}
```

The server automatically sends a `status` notification with `connected` when a connection is registered and ready to receive subscriptions, and another with `error` (carrying the error as `payload`) when an application event handler throws. Application handlers may be synchronous or `async`; returned `Future`s are awaited, so errors thrown asynchronously are captured, logged and reported as `status: error` while the connection stays usable. When an `EventRegister` is passed to `IONotificationConnector`, it also receives lifecycle events: `onConnected` (`connected`) when the connection is established, `onDisconnected` (`disconnected`) when it closes, and `onError` (`error`) when a handler fails or a socket error occurs. `IONotificationConnector.close()` follows the same cleanup path as a socket close: it removes the connection and dispatches `disconnected` exactly once to `eventRegister` (calling it after `onDone` or multiple times does not duplicate the event), with user handlers queued so they do not overlap. The same handler failure reporting is used by `ZapServer(notificationChannel: ...)`, which also invokes `app.onError` when an application handler throws. Disconnection status (`disconnected`) is synthesized by the client. These statuses are sent through `__zap_notification` using the `NotificationEvent` wire format.

Clients subscribe and unsubscribe by sending the reserved protocol events (normally handled by `ZapNotificationClient`):

```json
{"eventName": "__zap_subscribe", "payload": {"channel": "news"}}
{"eventName": "__zap_unsubscribe", "payload": {"channel": "news"}}
```

This is the same notification protocol implemented by the Python `FastApiNotificationConnector` and `SanicNotificationConnector`, so Dart notification clients can connect to Python notification servers and vice versa.

### Contributions are wellcome!

#### What's Next?
- [x] event management.
- [ ] comunication between clients.

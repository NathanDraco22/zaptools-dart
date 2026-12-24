<h1 align="center">Zaptools</h1>

<p align="center">
  <img src="assets/zaptools-logo-150.png" />
  <h3 align="center">
    A toolkit for Event-Driven websocket management
  <h3>
</p>
<p align="center">
  <a href="https://pub.dev/packages/zaptools_client">
    <img src="https://img.shields.io/badge/client-0.7.0-blue?logo=flutter" alt="Client Version" />
  </a>
    <a href="https://pub.dev/packages/zaptools_server">
    <img src="https://img.shields.io/badge/server-0.5.0-blue?logo=dart" alt="Server Version" />
  </a>
  <a href="https://github.com/invertase/melos">
    <img src="https://img.shields.io/badge/maintained%20with-melos-f700ff.svg?style=flat-square" alt="Maintained with Melos" />
  </a>
</p>

## Packages

| Name      | View Source                                                                                           |
|-----------|:------------------------------------------------------------------------------------------------------|
| Client    | [`zaptools_client`](https://github.com/NathanDraco22/zaptools-dart/tree/main/packages/zaptools_client)|
| Server    | [`zaptools_server`](https://github.com/NathanDraco22/zaptools-dart/tree/main/packages/zaptools_server)|

### Also Supported
| Lang               |Side  |View Source                                                                                           |
|:------------------:|:----:|:------------------------------------------------------------------------------------------------------|
|<a href="https://www.python.org" target="_blank"> <img src="https://upload.wikimedia.org/wikipedia/commons/archive/c/c3/20220730085403%21Python-logo-notext.svg" alt="python" width="25" height="25"/> </a>| Server |[`zaptools_python`](https://github.com/NathanDraco22/zaptools-python)|

## Getting started

Zaptools provides tools for building event-driven websocket integration. It is built on top websocket.

## Usage

**Server**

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

**Client (based on callbacks)**

```dart
  final zConsumer = ZapConsumer('ws://127.0.0.1:8000/')..connect();

  zConsumer.onConnected((eventData) {
    print('connected!');
  });

  zConsumer.onDisconnected((eventData) {
    print('disconnected!');
  });

  zConsumer.onEvent("myEvent", (eventData) { 
    print("myEvent Received");
  });


```

### Integrating with other frameworks (Server Side)

Zaptools can integrate with other frameworks that exposes the `HttpRequest` object of the `Dart:io` library, like Alfred framework.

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
    plugAndStartWithIO(req, reg);
  });
```
[Alfred](https://github.com/rknell/alfred) is a great framework to make server side apps with dart.

`EventRegister` has responsability to create events.
`plugAndStartWithIO` connect the `HttpRequest` with the `EventRegister` instance and upgrade the connection to websocket.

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

### Client Usage

In order to get a connection with the server, `zaptools-dart` provides the `ZapConsumer` client.

`ZapConsumer` triggers a callback when an event is invoked.

```dart
  final zConsumer = ZapConsumer('ws://127.0.0.1:8000/')..connect();

  zConsumer.onConnected((eventData) {
    print('connected!');
  });

  zConsumer.onDisconnected((eventData) {
    print('disconnected!');
  });

  zConsumer.onEvent("myEvent", (eventData) { 
    print("myEvent Received");
  });

```

**Sending Event**

`ZapConsumer` can send events to the server by using the `sendEvent` method:

```dart
zConsumer.sendEvent("eventName", "payload");
```

**Connect and Disconnect**

The `connect` method is used for both initial connections and reconnections to the server in case connection is lost.
```dart
zConsumer.connect();
```

The `disconnect` method closes the websocket connection with the server.
```dart
zConsumer.disconnect();
```

### Notification Channel

Zaptools provides a server-to-client notification channel on top of the same notification protocol in Python and Dart. Every registered connection receives notifications sent to `*all*` (or an empty/`null`/whitespace channel name). Concrete channels are created dynamically when a client subscribes to them.

**Server**

```dart
import 'package:zaptools_server/zaptools_server.dart';

final notifications = NotificationChannel();
final app = ZapServer(
  path: '/notifications',
  notificationChannel: notifications,
);

final server = await app.start();

// Normal events sent by clients are dispatched to application handlers,
// which can answer through the notification channel.
app.onEvent('chat', (context) {
  notifications.notify(
    'news',
    {'echo': context.payload['text']},
    headers: {'trace': context.headers['trace']},
  );
});

// Broadcast to every registered client.
notifications.notify('*all*', 'Server is up');

// Send only to clients subscribed to "news". Returns successful deliveries.
final sent = notifications.notify(
  'news',
  {'title': 'Hello'},
  headers: {'priority': 'high'},
);
```

With `notificationChannel`, `ZapServer` registers each connection in the channel, cleans it up on disconnect and handles `subscribe`/`unsubscribe`. Normal events continue to reach `app.onEvent(...)` handlers. You can also integrate notifications into another `dart:io` HTTP server or framework with `IONotificationConnector(request, notifications)` and an optional `eventRegister`:

```dart
final register = EventRegister();

register.onEvent('chat', (context) {
  notifications.notify(
    'news',
    {'echo': context.payload['text']},
    headers: {'trace': context.headers['trace']},
  );
});

final connector = IONotificationConnector(
  request,
  notifications,
  eventRegister: register,
);
await connector.start();
```

**Client (callbacks)**

```dart
import 'package:zaptools_client/zaptools_client.dart';

final client = ZapNotificationClient(
  Uri.parse('ws://127.0.0.1:8000/notifications?id=my-connection'),
);

client.onNotification((event) {
  if (event.type == NotificationType.status) {
    print('status: ${event.status?.value}');
  } else {
    print('${event.channel}: ${event.payload} ${event.headers}');
  }
});

await client.connect();
await client.subscribe('news');

// Send a normal event over the notification websocket.
await client.sendEvent('chat', {'text': 'hola'}, headers: {'trace': '1'});
```

**Client (stream)**

```dart
client.notifications.listen((event) {
  print('${event.type.value} ${event.status?.value} ${event.channel}');
});
```

`ZapNotificationClient` can use callbacks, the stream, or both; they receive the same events. The server sends `status: connected` when the connection is registered and ready to receive subscriptions, and `status: error` if an application handler fails. The client synthesizes `status: disconnected` once when the session ends and closes the stream.

**Auto reconnect**

Both `ZapNotificationClient` and `ZapConsumer` expose `enableAutoReconnect()` with a shared `ReconnectPolicy` (exponential backoff) plus `tryReConnect()`:

`tryReConnect()` keeps an already-connected session intact, and while its delay or connection attempt is active it absorbs connection losses so only one reconnection attempt runs (rescheduling automatic retries if the manual attempt genuinely fails).

```dart
client.enableAutoReconnect(
  policy: const ReconnectPolicy(
    initialDelay: Duration(seconds: 1),
    maxDelay: Duration(seconds: 30),
    backoffFactor: 2,
    maxAttempts: 5, // null means unlimited
  ),
);

await client.connect();
await client.subscribe('news'); // restored automatically after reconnect
// ...
client.disableAutoReconnect();
await client.disconnect();
```

Full examples are available in the package READMEs:
[`zaptools_client`](packages/zaptools_client/README.md) and [`zaptools_server`](packages/zaptools_server/README.md).

### Contributions are wellcome!

#### What's Next?
- [x] event management.
- [ ] comunication between clients.


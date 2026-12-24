# Zaptools
A toolkit for Event-Driven websocket management

## Getting started

Zaptools provides tools for building event-driven websocket integration. It is built on top websocket.

## Usage

In order to get a connection with the server, `zaptools-dart` provides a client based on callbacks.

`ZapConsumer` trigger a callback when a event is invoked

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

  zConsumer.onAnyEvent((eventData) {
    print("event received");
  });


```

**Sending Event**

Both `ZapConsumer` and `ZapSubscriber` can send events to the server by the method `send`

```dart
zConsumer.sendEvent("eventName", "payload");
```
**Connect, Disconnect, tryReconnect**

`connect` method is used for both intitial connections and reconnections to the server in case connection lost.
```dart
zConsumer.connect();
```

`disconnect` method, close the websocket connection with the server.
```dart
zConsumer.disconnect();
```

## Notification client

`ZapNotificationClient` implements the Zaptools notification protocol and offers both callbacks (`onNotification`) and a single-subscription stream (`notifications`). Both APIs receive the same events and can be used together.

```dart
import 'package:zaptools_client/zaptools_client.dart';

final client = ZapNotificationClient(
  Uri.parse('ws://127.0.0.1:8000/notifications?id=my-connection'),
);
```

**Callbacks**

```dart
client.onNotification((event) {
  if (event.type == NotificationType.status) {
    print('status: ${event.status?.value}');
  } else {
    print('message on ${event.channel}: ${event.payload} ${event.headers}');
  }
});

await client.connect();
await client.subscribe('news');
await client.unsubscribe('news');
await client.disconnect();
```

**Stream**

```dart
await client.connect();
await client.subscribe('news');

await for (final event in client.notifications) {
  if (event.type == NotificationType.status) {
    print('status: ${event.status?.value}');
  } else {
    print('${event.channel}: ${event.payload} ${event.headers}');
  }
}
```

The server sends `NotificationType.status` with `NotificationStatus.connected` once the connection is registered and ready to receive subscriptions, and `error` if an application event handler fails. The client synthesizes `NotificationStatus.disconnected` when the session ends (once) and then closes the `notifications` stream.

`connect` buffers events until `notifications` is listened to, so the initial `connected` status is not lost. Notifications sent to `*all*` (or an empty channel, or `allChannel`) reach every connected client. Concrete channels are created dynamically on `subscribe`; `unsubscribe(channel)` stops receiving messages from a channel. Calling `connect()` again after a disconnection keeps registered callbacks and exposes a fresh `notifications` stream.

### Contributions are wellcome!
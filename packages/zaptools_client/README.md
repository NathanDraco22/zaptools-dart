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

**Sending events**

`sendEvent` sends normal Zaptools events over the notification websocket, using the same wire format as `ZapConsumer.sendEvent` (`eventName`, `payload` and optional `headers`). Events are not queued offline: calling it while not connected throws an `Exception`.

```dart
await client.connect();
await client.sendEvent('chat', {'text': 'hola'}, headers: {'trace': '1'});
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

## Auto reconnect

`ZapNotificationClient` and `ZapConsumer` share the same reconnection support. Enable it with `enableAutoReconnect()`; after an unexpected disconnection the client retries with exponential backoff. Subscriptions made with `subscribe()` are restored automatically after the notification client reconnects.

```dart
client.enableAutoReconnect(
  policy: const ReconnectPolicy(
    initialDelay: Duration(seconds: 1),
    maxDelay: Duration(seconds: 30),
    backoffFactor: 2,
    maxAttempts: 5, // null means unlimited attempts
  ),
);

await client.connect();
await client.subscribe('news'); // restored automatically after reconnecting

// Manual single reconnection attempt.
await client.tryReConnect(const Duration(seconds: 2));

client.disableAutoReconnect();
await client.disconnect();
```

`disconnect()` cancels any pending automatic reconnection and also invalidates an attempt that is already waiting for the websocket handshake, closing its socket instead of leaving an orphaned session. `disableAutoReconnect()` cancels pending timers and in-flight attempts, and `tryReConnect()` cancels any pending automatic timer and invalidates in-flight attempts before waiting its `period`, so only one socket is opened. While the manual attempt waits or connects, connection losses are absorbed by it instead of triggering a parallel automatic retry; a failed `tryReConnect()` keeps automatic reconnection enabled and reschedules the automatic retry timer, while a superseded/cancelled attempt never overwrites the state of a newer online session (`ZapConsumer` only reports `offline` for a genuine failure when no active session exists). If the client is already connected when the `period` elapses, `tryReConnect()` completes successfully without opening a new socket, keeping the live session and its stream untouched. Calling `enableAutoReconnect()` while a retry timer is pending reschedules it with the new policy, while an in-flight automatic attempt is left to finish and reschedule using the new policy if it fails. A failed manual `connect()` also resumes automatic reconnection before rethrowing when auto reconnect is enabled (and does nothing extra when it is disabled). The same behavior applies to `ZapConsumer`, which additionally ignores events from a replaced session; calling `connect()` while already online closes the previous socket safely, while `tryReConnect()` keeps an existing online session. A failed initial `connect()` still throws.

The same API is available on `ZapConsumer`:

```dart
final consumer = ZapConsumer(Uri.parse('ws://127.0.0.1:8000/'));
consumer.enableAutoReconnect(
  policy: const ReconnectPolicy(initialDelay: Duration(seconds: 1)),
);
await consumer.connect();
```

### Contributions are wellcome!
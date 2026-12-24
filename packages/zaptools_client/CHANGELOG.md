## 0.7.0
- Added automatic reconnection to `ZapNotificationClient` and `ZapConsumer` via
  `enableAutoReconnect()` / `disableAutoReconnect()` with a shared
  `ReconnectPolicy` (exponential backoff, max delay and optional max attempts).
- Added `tryReConnect()` to `ZapNotificationClient` for parity with `ZapConsumer`.
- `ZapNotificationClient` now remembers channel subscriptions and restores them
  automatically after a reconnection; callbacks are preserved and a fresh
  `notifications` stream is created.
- Manual `disconnect()` cancels any pending automatic reconnection.
- Added `ZapNotificationClient.sendEvent()` to send normal Zaptools events over
  the notification websocket (optional `headers`, throws when not connected;
  events are not queued offline).
- Cancelling or superseding a connection attempt now invalidates in-flight
  handshakes: `disconnect()`, `disableAutoReconnect()` and `tryReConnect()`
  cancel any pending automatic timer and discard an attempt that is still
  waiting for `channel.ready`, closing its socket instead of publishing a live
  session. `tryReConnect()` no longer overlaps with a pending automatic timer.
- `ZapConsumer` ignores events from a stale session (old `onData`/`onError`/
  `onDone` callbacks no longer update state, emit `disconnected` or cancel a
  newer subscription), and reconnecting while online closes the previous
  socket safely.
- A failed or superseded `tryReConnect()` is distinguished internally
  (`connected` / `failed` / `cancelled`): `ZapConsumer` only reports `offline`
  on a genuine failure with no active session, so late attempts no longer
  overwrite a newer online session.
- Automatic reconnection stays active while enabled: failed `tryReConnect()`,
  `enableAutoReconnect()` during a pending timer or in-flight attempt, and a
  failed manual `connect()` now reschedule/continue retries with the updated
  policy instead of silently stopping. Explicit `disconnect()` and
  `disableAutoReconnect()` still cancel pending/in-flight attempts and stop
  retrying.
- `tryReConnect()` now absorbs automatic reconnection while its delay or
  connection attempt is active: a session loss during that window does not
  trigger a parallel automatic retry (the manual attempt reconnects, or
  reschedules automatic retries if it genuinely fails). When the delay elapses
  with a live session, `tryReConnect()` completes successfully without closing
  or reopening it.

## 0.6.0
- Added `ZapNotificationClient` for the Zaptools notification protocol
  (compatible with the Python server).
- Added notification models: `NotificationEvent`, `NotificationType`,
  `NotificationStatus` and `allChannel`.
- Supports callbacks (`onNotification`) and a single-subscription stream
  (`notifications`) simultaneously, channel subscriptions (`subscribe` /
  `unsubscribe`) and basic reconnection.

## 0.5.0
- Updated Dependencies
- BREAKING: now client can receive a json object without `headers` and empty `payload`
```json
{
    "eventName": "empty-event",
    "payload": null
}
```
Previous version without headers key will throw an exception


## 0.4.1
- Added `isConnected` property
- Added `currentConnectionState` property
- Update docs

## 0.4.0
- Removed unnecesary zapsubscriber
- added `onAnyEvent`

## 0.3.0
- Updated Dependencies
- BREAKING: connect method receive a URI object instead String.
- BREAKING: require `Dart ^3.5`

## 0.2.5
- Updated Readme

## 0.2.1

- Fixed Logs
- ZapClientState renamed
- tryReConnect added

## 0.1.3

- Fixed Logs
- Exposed EventData object


## 0.1.2

- Update screenshots

## 0.1.1

- Review with server.
- Added screenshots.


## 0.1.0

- Initial version.

## 0.5.0
- Added optional `eventRegister` parameter to `IONotificationConnector` so it
  can handle normal Zaptools events in addition to the channel's internal
  notification handlers.
- Reserved `__zap_subscribe` / `__zap_unsubscribe` events are never exposed to
  the user `EventRegister`.
- Errors thrown by user event handlers (synchronously or asynchronously) are
  awaited, logged and reported to the client as a `status: error` notification,
  keeping the connection usable. Handler failures also invoke the user
  `onError` callback when registered.
- `IONotificationConnector` now dispatches lifecycle events to the optional
  `EventRegister`: `connected` on connection, `disconnected` on close, and
  `error` on handler failures or socket errors, with the same `status: error`
  notification behavior. Throwing user `onError`/lifecycle handlers are
  isolated and logged.
- `ZapServer(notificationChannel: ...)` dispatches normal events to
  `app.onEvent(...)` handlers, which can respond through
  `NotificationChannel.notify(...)`, and now also runs `app.onError` when an
  application handler fails.
- `IONotificationConnector.close()` now cleans up the connection and dispatches
  `disconnected` exactly once to the `eventRegister` (same lifecycle as a socket
  close), without duplicating the event when called again or after `onDone`;
  user handlers remain serialized through the connector queue.
- `NotificationChannel` safely handles connection id replacement: registering a
  new connection with an existing id clears the previous subscriptions, while
  `subscribe`, `unsubscribe` and late cleanup from a stale connection sharing
  the active id are ignored (a stale `subscribe` cannot replace the active
  connection or clear its subscriptions, and deliveries continue reaching the
  current connection).

## 0.4.0
- Added server-side notifications support:
  - `NotificationChannel` notification hub with dynamic channels, `*all*` broadcasts, subscriptions and error isolation.
  - `NotificationEvent`, `NotificationType`, `NotificationStatus` and protocol constants.
  - `IONotificationConnector` for integrating notifications with `dart:io` HTTP servers.
  - `ZapServer(notificationChannel: ...)` support, including `?id=` connection ids, automatic `connected` status and `error` status when an application handler throws.

## 0.3.0
- Updated dependencies
- BREAKING: require `Dart ^3.5`

## 0.2.5
- Updated Docs

## 0.2.1

- Bump version

## 0.1.3

- Bump version

## 0.1.2

- Update screenshots

## 0.1.1

- Added room support.
- Added room manager.
- Added screenshots

## 0.1.0

- Initial version.

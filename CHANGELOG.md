## 0.0.1

- Initial version.

## 0.0.2

- Based on Streams

## 0.0.3

- Formatter and remove debugs

## 0.1.0

- Major update: Client and Server
- Server tools added
- Updated client tools
- migration to monorepo

## 0.5.0

- Added notification channel support for Dart client and server:
  - `zaptools_client 0.7.0`: `ZapNotificationClient` with callbacks (`onNotification`) and stream (`notifications`), `sendEvent(...)` for sending normal Zaptools events over the notification websocket, `NotificationEvent`, `NotificationType`, `NotificationStatus` and `allChannel`; automatic reconnection (`enableAutoReconnect` / `disableAutoReconnect` with `ReconnectPolicy`) shared with `ZapConsumer`, `tryReConnect()` and automatic subscription restore.
  - `zaptools_server 0.5.0`: `NotificationChannel`, `NotificationEvent`, `IONotificationConnector` (with optional `eventRegister` for normal events and `status: error` reporting on handler failures) and `ZapServer(notificationChannel: ...)` with `app.onEvent(...)` support, dynamic channels, `*all*` broadcasts and automatic status notifications.
- Added notification usage examples to the root, client and server READMEs.
- Hardened reconnection and connection-id replacement: manual `tryReConnect()` keeps a live session and absorbs automatic retry during its wait, while stale notification `subscribe` calls from replaced connection ids are ignored without disturbing the active connection.
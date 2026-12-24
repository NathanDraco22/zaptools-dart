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
  - `zaptools_client 0.6.0`: `ZapNotificationClient` with callbacks (`onNotification`) and stream (`notifications`), `NotificationEvent`, `NotificationType`, `NotificationStatus` and `allChannel`.
  - `zaptools_server 0.4.0`: `NotificationChannel`, `NotificationEvent`, `IONotificationConnector` and `ZapServer(notificationChannel: ...)` with dynamic channels, `*all*` broadcasts and automatic status notifications.
- Added notification usage examples to the root, client and server READMEs.
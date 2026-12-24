import 'dart:async';

import 'package:zaptools_client/zaptools_client.dart';

Future<void> main() async {
  final client = ZapNotificationClient(Uri.parse('ws://127.0.0.1:8000/'));

  // Callback API.
  client.onNotification((event) {
    print('callback: ${event.type.value} '
        '${event.status?.value ?? ''} ${event.channel ?? ''} ${event.payload}');
  });

  client.enableAutoReconnect(
    policy: const ReconnectPolicy(
      initialDelay: Duration(seconds: 1),
      maxDelay: Duration(seconds: 30),
      maxAttempts: 5,
    ),
  );

  await client.connect();

  // Stream API (receives the same events, including the buffered `connected`).
  final subscription = client.notifications.listen((event) {
    print('stream: ${event.type.value} '
        '${event.status?.value ?? ''} ${event.channel ?? ''} ${event.payload}');
  });

  await client.subscribe('news');
  await client.subscribe('alerts');

  // Send a normal Zaptools event over the notification websocket.
  await client.sendEvent('chat', {'text': 'hola'}, headers: {'trace': '1'});

  // Keep the example running until interrupted.
  await Future<void>.delayed(const Duration(seconds: 10));

  await client.unsubscribe('news');
  await subscription.cancel();
  client.disableAutoReconnect();
  await client.disconnect();
}

import 'dart:async';

import 'package:zaptools_server/zaptools_server.dart';

Future<void> main() async {
  final notifications = NotificationChannel();
  final app = ZapServer(
    port: 8000,
    path: '/notifications',
    notificationChannel: notifications,
  );

  app.onConnected((context) {
    print('client connected: ${context.connection.id}');
  });

  app.onEvent('hello', (context) {
    context.connection.send('bye', 'see ya!');
  });

  final server = await app.start();
  print(
    'Notifications server listening on ws://localhost:${server.port}/notifications',
  );

  Timer.periodic(const Duration(seconds: 5), (_) {
    final sent = notifications.notify(
      '*all*',
      'ping',
      headers: {'source': 'example'},
    );
    print('notification sent to $sent connections');
  });
}

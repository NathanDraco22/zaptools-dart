/// Broadcast channel used by the server to deliver notifications to every
/// connected client.
const String allChannel = '*all*';

/// Kind of a notification event.
enum NotificationType {
  status('status'),
  message('message');

  const NotificationType(this.value);

  /// Wire value used by the notification protocol.
  final String value;

  /// Parses a wire value into a [NotificationType].
  ///
  /// Throws a [FormatException] if [value] is not a valid notification type.
  static NotificationType fromValue(Object? value) {
    for (final type in NotificationType.values) {
      if (type.value == value) return type;
    }
    throw FormatException('Invalid notification type: $value');
  }
}

/// Status of a [NotificationType.status] notification.
enum NotificationStatus {
  connected('connected'),
  disconnected('disconnected'),
  error('error');

  const NotificationStatus(this.value);

  /// Wire value used by the notification protocol.
  final String value;

  /// Parses a wire value into a [NotificationStatus].
  ///
  /// Throws a [FormatException] if [value] is not a valid notification status.
  static NotificationStatus fromValue(Object? value) {
    for (final status in NotificationStatus.values) {
      if (status.value == value) return status;
    }
    throw FormatException('Invalid notification status: $value');
  }
}

/// A notification event exchanged with the Zaptools notification server.
class NotificationEvent {
  NotificationEvent({
    required this.type,
    this.status,
    this.channel,
    this.payload,
    this.headers = const {},
  });

  /// Builds a [NotificationEvent] from a decoded JSON notification payload.
  ///
  /// Throws a [FormatException] when `type` or `status` is invalid.
  factory NotificationEvent.fromMap(Map<String, dynamic> map) {
    final type = NotificationType.fromValue(map['type']);

    final rawStatus = map['status'];
    final status =
        rawStatus == null ? null : NotificationStatus.fromValue(rawStatus);

    final headers = <String, dynamic>{};
    final rawHeaders = map['headers'];
    if (rawHeaders is Map) {
      rawHeaders.forEach((key, value) {
        if (key is String) {
          headers[key] = value;
        }
      });
    }

    final rawChannel = map['channel'];

    return NotificationEvent(
      type: type,
      status: status,
      channel: rawChannel is String ? rawChannel : null,
      payload: map['payload'],
      headers: headers,
    );
  }

  final NotificationType type;
  final NotificationStatus? status;
  final String? channel;
  final dynamic payload;
  final Map<String, dynamic> headers;

  /// Converts this event to the wire map expected by the server protocol.
  Map<String, dynamic> toMap() => {
        'type': type.value,
        'status': status?.value,
        'channel': channel,
        'payload': payload,
        'headers': headers,
      };

  @override
  String toString() {
    return 'NotificationEvent(type: ${type.value}, status: ${status?.value}, '
        'channel: $channel, payload: $payload, headers: $headers)';
  }
}

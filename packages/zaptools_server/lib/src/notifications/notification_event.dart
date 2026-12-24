/// Reserved event and channel constants for the notification protocol.
///
/// These match the Python implementation in
/// `zaptools-python/zaptools/notifications.py`.
const String allChannel = '*all*';
const String notificationEvent = '__zap_notification';
const String subscribeEvent = '__zap_subscribe';
const String unsubscribeEvent = '__zap_unsubscribe';

/// Type of a notification event.
enum NotificationType {
  status('status'),
  message('message');

  const NotificationType(this.value);

  /// Wire value used by the notification protocol.
  final String value;
}

/// Status carried by a [NotificationType.status] notification.
enum NotificationStatus {
  connected('connected'),
  disconnected('disconnected'),
  error('error');

  const NotificationStatus(this.value);

  /// Wire value used by the notification protocol.
  final String value;
}

/// Normalizes a channel name.
///
/// `null`, empty and whitespace-only values are normalized to [allChannel].
String normalizeChannel(String? channel) {
  if (channel == null) return allChannel;
  final normalized = channel.trim();
  return normalized.isEmpty ? allChannel : normalized;
}

/// Notification payload exchanged between the server and its clients.
class NotificationEvent {
  NotificationEvent({
    required this.type,
    this.status,
    this.channel,
    this.payload,
    Map<String, dynamic>? headers,
  }) : headers = headers ?? <String, dynamic>{};

  final NotificationType type;
  final NotificationStatus? status;
  final String? channel;
  final dynamic payload;
  final Map<String, dynamic> headers;

  /// Serializes the notification using the protocol wire format.
  Map<String, dynamic> toMap() {
    return {
      'type': type.value,
      'status': status?.value,
      'channel': channel,
      'payload': payload,
      'headers': headers,
    };
  }

  /// Parses a notification from its protocol wire format.
  ///
  /// Throws a [FormatException] when `type` or `status` are invalid.
  /// Non-map `headers` are normalized to an empty map.
  factory NotificationEvent.fromMap(Map<String, dynamic> data) {
    final rawType = data['type'];
    final type = _parseType(rawType);
    if (type == null) {
      throw FormatException('Invalid notification type: $rawType');
    }

    final rawStatus = data['status'];
    NotificationStatus? status;
    if (rawStatus != null) {
      status = _parseStatus(rawStatus);
      if (status == null) {
        throw FormatException('Invalid notification status: $rawStatus');
      }
    }

    final rawHeaders = data['headers'];
    final headers = <String, dynamic>{};
    if (rawHeaders is Map) {
      rawHeaders.forEach((key, value) {
        headers[key.toString()] = value;
      });
    }

    final rawChannel = data['channel'];
    return NotificationEvent(
      type: type,
      status: status,
      channel: rawChannel is String ? rawChannel : null,
      payload: data['payload'],
      headers: headers,
    );
  }

  static NotificationType? _parseType(dynamic value) {
    for (final type in NotificationType.values) {
      if (type.value == value) return type;
    }
    return null;
  }

  static NotificationStatus? _parseStatus(dynamic value) {
    for (final status in NotificationStatus.values) {
      if (status.value == value) return status;
    }
    return null;
  }
}

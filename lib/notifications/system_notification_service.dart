import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:firebase_messaging/firebase_messaging.dart';

/// Shows a system-tray notification while FCM is received in the foreground.
class SystemNotificationService {
  SystemNotificationService._();

  static const MethodChannel _channel =
      MethodChannel('com.ugotaxi.user/system_notifications');

  static Future<void> showForegroundMessage(RemoteMessage message) async {
    if (kIsWeb) return;
    final expiry = DateTime.tryParse(
      (message.data['expires_at'] ?? message.data['expiresAt'] ?? '').toString(),
    );
    if (expiry != null && !expiry.isAfter(DateTime.now())) return;
    final title =
        message.notification?.title ?? message.data['title']?.toString() ?? '';
    final body = message.notification?.body ??
        message.data['body']?.toString() ??
        message.data['message']?.toString() ??
        '';
    if (title.trim().isEmpty && body.trim().isEmpty) return;

    final type = (message.data['type'] ??
            message.data['event'] ??
            message.data['action'] ??
            '')
        .toString()
        .toLowerCase();
    final rideStatusTypes = {
      'driver_assigned',
      'accepted',
      'driver_accepted',
      'arriving',
      'arrived',
      'driver_arrived',
      'started',
      'trip_started',
      'picked_up',
      'in_progress',
      'ontrip',
      'completed',
      'trip_completed',
      'ride_cancelled',
      'driver_rejected',
    };
    final systemTypes = {
      'admin_broadcast',
      'broadcast',
      'promotion',
      'daily_earnings',
      'weekly_payout',
      'incentive_unlocked',
      'account_approved',
      'kyc_rejected',
      'document_expiring',
      'low_rating_warning',
      'surge_pricing',
      'quest_bonus',
      'system',
    };
    if (!rideStatusTypes.contains(type) && !systemTypes.contains(type)) return;

    final rawId = message.data['notificationId'] ??
        message.data['ride_id'] ??
        message.messageId;
    final id =
        (rawId?.toString().hashCode ?? DateTime.now().millisecondsSinceEpoch) &
            0x7fffffff;
    try {
      await _channel.invokeMethod<bool>('showSystemNotification', {
        'title': title,
        'body': body,
        'id': id,
        'isRideStatus': rideStatusTypes.contains(type),
      });
    } on MissingPluginException {
      // Android's native method channel is not available on non-Android targets.
    } on PlatformException catch (error) {
      debugPrint(
          'Unable to show foreground system notification: ${error.message}');
    }
  }
}

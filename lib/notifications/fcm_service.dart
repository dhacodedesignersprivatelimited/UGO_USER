// ignore_for_file: depend_on_referenced_packages

import 'dart:async';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '/app_state.dart';
import '/backend/api_requests/api_calls.dart';
import '/ride_request/ride_request_screen.dart';
import '/flutter_flow/nav/nav.dart';
import 'ride_chat_in_app_banner.dart';
import 'system_notification_service.dart';

/// Background message handler - MUST be top-level function.
/// Runs when app is in background/terminated and a data message is received.
@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  if (kDebugMode) {
    print('🔔 [FCM Background] ${message.messageId}: ${message.data}');
  }
  // No navigation possible here - runs in separate isolate.
  // User tap will trigger onMessageOpenedApp or getInitialMessage.
}

/// FCM payload keys (backend may use different conventions).
const _kRideId = 'ride_id';
const _kRideIdAlt = 'rideId';
const _kRideIdAlt2 = 'rideID';
const _kType = 'type';
const _kTypeAlt = 'event';
const _kTypeAlt2 = 'action';

/// Ride-related notification types that should open [RideRequestScreen].
const _kRideEventTypes = {
  'driver_assigned',
  'accepted',
  'arriving',
  'arrived',
  'started',
  'picked_up',
  'in_progress',
  'ontrip',
};

/// Completion types that should open the active ride flow, which presents rating in its sheet.
const _kCompletedTypes = {'completed', 'complete'};

/// Backend `rideChatPush.service` sends `data.type = ride_chat`.
bool _isRideChatData(Map<String, dynamic> data) =>
    _getEventType(data) == 'ride_chat';

bool _isExpiredMessage(Map<String, dynamic> data) {
  final rawExpiry = data['expires_at'] ?? data['expiresAt'];
  if (rawExpiry == null) return false;
  final expiry = DateTime.tryParse(rawExpiry.toString());
  return expiry != null && !expiry.isAfter(DateTime.now());
}

/// Extracts ride ID from FCM data payload.
int? _getRideId(Map<String, dynamic> data) {
  final raw = data[_kRideId] ?? data[_kRideIdAlt] ?? data[_kRideIdAlt2];
  if (raw == null) return null;
  if (raw is int) return raw;
  return int.tryParse(raw.toString());
}

/// Extracts event/type from FCM data payload.
String? _getEventType(Map<String, dynamic> data) {
  final raw = data[_kType] ?? data[_kTypeAlt] ?? data[_kTypeAlt2];
  if (raw == null) return null;
  return raw.toString().toLowerCase().trim();
}

/// Handles navigation for ride-related push notifications.
void _handleRideNotification(
  GoRouter router,
  int rideId,
  String? eventType,
) {
  if (_kCompletedTypes.contains(eventType)) {
    router.goNamed(
      RideRequestScreen.routeName,
      queryParameters: {'rideId': rideId.toString()},
    );
    return;
  }
  if (_kRideEventTypes.contains(eventType) || eventType == null) {
    router.pushNamed(
      RideRequestScreen.routeName,
      queryParameters: {'rideId': rideId.toString()},
    );
  }
}

String _rideChatPlatformLabel() {
  if (kIsWeb) return 'web';
  switch (defaultTargetPlatform) {
    case TargetPlatform.iOS:
      return 'ios';
    case TargetPlatform.android:
      return 'android';
    default:
      return 'other';
  }
}

void _syncRideChatDeviceToken(String? token) {
  if (token == null || token.isEmpty) return;
  if (FFAppState().userid == 0) return;
  final access = FFAppState().accessToken;
  if (access.isEmpty) return;
  unawaited(
    RideChatRegisterDeviceTokenCall.call(
      fcmToken: token,
      platform: _rideChatPlatformLabel(),
      accessToken: access,
    ),
  );
}

/// Sets up Firebase Cloud Messaging handlers.
/// Call from [MyApp.initState] after router is created.
void setupFirebaseMessaging(GoRouter router) {
  final messaging = FirebaseMessaging.instance;

  // 0. Get and store FCM token for backend + chat push registry
  messaging.getToken().then((token) {
    if (token != null && token.isNotEmpty) {
      FFAppState().fcmToken = token;
      _syncRideChatDeviceToken(token);
      if (kDebugMode) {
        print('🔔 FCM Token: ${token.substring(0, 20)}...');
      }
    }
  });
  messaging.onTokenRefresh.listen((token) {
    FFAppState().fcmToken = token;
    _syncRideChatDeviceToken(token);
    if (kDebugMode) {
      print('🔔 FCM Token refreshed');
    }
  });

  // 1. Request permission (iOS, Android 13+)
  if (!kIsWeb) {
    messaging
        .requestPermission(
      alert: true,
      badge: true,
      sound: true,
    )
        .then((s) {
      if (kDebugMode) {
        print('🔔 FCM Permission: $s');
      }
    });
  }

  // 2. Foreground messages: surface notifications in the system tray only.
  FirebaseMessaging.onMessage.listen((RemoteMessage message) {
    if (kDebugMode) {
      print(
          '🔔 [FCM Foreground] ${message.notification?.title ?? message.messageId}');
    }
    final raw = message.data;
    if (_isExpiredMessage(raw)) return;
    unawaited(SystemNotificationService.showForegroundMessage(message));
    if (raw.isEmpty) return;
    final data = Map<String, dynamic>.from(raw);

    if (_isRideChatData(data)) {
      final rideId = _getRideId(data);
      if (rideId != null && FFAppState().userid != 0) {
        FFAppState().currentRideId = rideId;
        FFAppState().bookingInProgress = true;
        showRideChatInAppFromForegroundFcm(router, message, data, rideId);
      }
      return;
    }

    final rideId = _getRideId(data);
    if (rideId != null) {
      // Update booking state so Home knows we have an active ride
      FFAppState().currentRideId = rideId;
      FFAppState().bookingInProgress = true;
    }
  });

  // 3. User tapped notification (app was in background)
  FirebaseMessaging.onMessageOpenedApp.listen((RemoteMessage message) {
    if (kDebugMode) {
      print('🔔 [FCM OpenedApp] ${message.data}');
    }
    final raw = message.data;
    if (_isExpiredMessage(raw)) return;
    if (raw.isEmpty) return;
    final data = Map<String, dynamic>.from(raw);

    if (_isRideChatData(data)) {
      final rideId = _getRideId(data);
      if (rideId != null && FFAppState().userid != 0) {
        FFAppState().currentRideId = rideId;
        FFAppState().bookingInProgress = true;
        openRideChatFromFcmData(router, data);
      }
      return;
    }

    final rideId = _getRideId(data);
    final eventType = _getEventType(data);

    if (rideId != null && FFAppState().userid != 0) {
      FFAppState().currentRideId = rideId;
      FFAppState().bookingInProgress = true;
      _handleRideNotification(router, rideId, eventType);
    }
  });

  // 4. App launched from terminated state via notification tap
  messaging.getInitialMessage().then((RemoteMessage? message) {
    if (message == null) return;
    if (kDebugMode) {
      print('🔔 [FCM Initial] ${message.data}');
    }
    final raw = message.data;
    if (_isExpiredMessage(raw)) return;
    if (raw.isEmpty) return;
    final data = Map<String, dynamic>.from(raw);

    if (_isRideChatData(data)) {
      final rideId = _getRideId(data);
      if (rideId != null && FFAppState().userid != 0) {
        FFAppState().currentRideId = rideId;
        FFAppState().bookingInProgress = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          openRideChatFromFcmData(router, data);
        });
      }
      return;
    }

    final rideId = _getRideId(data);
    final eventType = _getEventType(data);

    if (rideId != null && FFAppState().userid != 0) {
      FFAppState().currentRideId = rideId;
      FFAppState().bookingInProgress = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _handleRideNotification(router, rideId, eventType);
      });
    }
  });
}

/// After login/registration sets [FFAppState.accessToken] and userid, register FCM for chat pushes.
void syncRideChatFcmRegistration() {
  _syncRideChatDeviceToken(FFAppState().fcmToken);
}

import 'dart:async';
import 'dart:io';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/network/supabase_client.dart';

@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  // Background/terminated messages are handled by the system by default.
  // This handler is registered to avoid missing message issues on some platforms.
}

class NotificationService {
  NotificationService._();
  static final NotificationService instance = NotificationService._();

  final FirebaseMessaging _messaging = FirebaseMessaging.instance;
  final FlutterLocalNotificationsPlugin _localNotifications =
      FlutterLocalNotificationsPlugin();

  StreamSubscription<AuthState>? _authSub;
  StreamSubscription<String>? _tokenRefreshSub;
  StreamSubscription<RemoteMessage>? _onMessageSub;
  StreamSubscription<RemoteMessage>? _onMessageOpenedSub;

  String? _lastToken;
  String? _currentUserId;
  bool _initialized = false;

  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;

    try {
      FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);
    } catch (_) {}

    await _initLocalNotifications();
    await _requestPermission();

    _authSub = supabase.auth.onAuthStateChange.listen((state) {
      final user = state.session?.user;

      if (user != null) {
        if (_currentUserId != user.id) {
          _currentUserId = user.id;
          _lastToken = null;
        }
        _registerTokenForCurrentUser();
      } else {
        if (_currentUserId != null) {
          _clearTokenForUser(_currentUserId!);
        }
        _currentUserId = null;
        _lastToken = null;
      }
    });

    try {
      _tokenRefreshSub = _messaging.onTokenRefresh.listen((newToken) {
        _lastToken = null;
        _registerTokenForCurrentUser();
      });
    } catch (_) {}

    _onMessageSub?.cancel();
    _onMessageSub = FirebaseMessaging.onMessage.listen((RemoteMessage message) {
      if (kDebugMode) {
        debugPrint('FCM foreground message: ${message.messageId}');
      }
      _showLocalNotification(message);
    });

    _onMessageOpenedSub?.cancel();
    _onMessageOpenedSub = FirebaseMessaging.onMessageOpenedApp.listen((RemoteMessage message) {
      if (kDebugMode) {
        debugPrint('FCM notification tapped: ${message.messageId}');
      }
    });

    try {
      final initialMessage = await _messaging.getInitialMessage();
      if (initialMessage != null && kDebugMode) {
        debugPrint('FCM initial message: ${initialMessage.messageId}');
      }
    } catch (_) {}

    // `all_users` is subscribed per signed-in account (see
    // _registerTokenForCurrentUser) and unsubscribed on logout, so a
    // logged-out device does not keep receiving broadcast notifications.

    final sessionUser = supabase.auth.currentUser;
    if (sessionUser != null) {
      _currentUserId = sessionUser.id;
      _registerTokenForCurrentUser();
    }
  }

  Future<void> _initLocalNotifications() async {
    const androidSettings = AndroidInitializationSettings('@mipmap/ic_launcher');
    const iosSettings = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    );
    const initSettings = InitializationSettings(
      android: androidSettings,
      iOS: iosSettings,
    );
    try {
      await _localNotifications.initialize(initSettings);
    } catch (e) {
      if (kDebugMode) {
        debugPrint('Local notifications init error: $e');
      }
    }

    const androidChannel = AndroidNotificationChannel(
      'mrpizza_orders',
      'Order Updates',
      description: 'Notifications for order status updates',
      importance: Importance.high,
    );
    const dealsChannel = AndroidNotificationChannel(
      'mrpizza_deals',
      'Deals & Offers',
      description: 'Notifications for deals, offers and new menu items',
      importance: Importance.high,
    );
    try {
      final androidPlugin = _localNotifications
          .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();
      await androidPlugin?.createNotificationChannel(androidChannel);
      await androidPlugin?.createNotificationChannel(dealsChannel);
    } catch (_) {}
  }

  Future<void> _showLocalNotification(RemoteMessage message) async {
    final notification = message.notification;
    final title = notification?.title ?? message.data['title']?.toString() ?? 'Mr. Pizza';
    final body = notification?.body ?? message.data['body']?.toString() ?? '';
    final type = message.data['type']?.toString() ?? '';

    String channelId = 'mrpizza_orders';
    String channelName = 'Order Updates';
    String channelDesc = 'Notifications for order status updates';
    if (type == 'deal' || type == 'offer' || type == 'menu' || type == 'promo') {
      channelId = 'mrpizza_deals';
      channelName = 'Deals & Offers';
      channelDesc = 'Notifications for deals, offers and new menu items';
    }

    AndroidNotificationDetails androidDetails = AndroidNotificationDetails(
      channelId,
      channelName,
      channelDescription: channelDesc,
      importance: Importance.high,
      priority: Priority.high,
    );
    const iosDetails = DarwinNotificationDetails();
    final details = NotificationDetails(android: androidDetails, iOS: iosDetails);

    try {
      await _localNotifications.show(
        DateTime.now().millisecondsSinceEpoch ~/ 1000,
        title,
        body,
        details,
      );
    } catch (e) {
      if (kDebugMode) {
        debugPrint('Local notification show error: $e');
      }
    }
  }

  Future<void> _requestPermission() async {
    try {
      if (Platform.isIOS) {
        await _messaging.requestPermission(
          alert: true,
          badge: true,
          sound: true,
          provisional: false,
        );
      } else {
        await _messaging.requestPermission(
          alert: true,
          badge: true,
          sound: true,
        );
        // Android 13+ - also request via local notifications if needed
        try {
          await _localNotifications
              .resolvePlatformSpecificImplementation<
                  AndroidFlutterLocalNotificationsPlugin>()
              ?.requestNotificationsPermission();
        } catch (_) {}
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FCM permission error: $e');
      }
    }
  }

  Future<void> _registerTokenForCurrentUser() async {
    final userId = _currentUserId ?? supabase.auth.currentUser?.id;
    if (userId == null) return;

    try {
      String? token;
      try {
        token = await _messaging.getToken();
      } catch (_) {
        return;
      }
      if (token == null || token.isEmpty) return;
      if (_lastToken == token) return;

      final platform = kIsWeb
          ? 'web'
          : Platform.isAndroid
              ? 'android'
              : Platform.isIOS
                  ? 'ios'
                  : 'other';

      // Claim this device token for the signed-in account. The RPC removes it
      // from any account that previously used this device, so switching
      // accounts on one phone cannot leave the old account receiving pushes.
      try {
        await supabase.rpc('register_fcm_token', params: {
          'p_token': token,
          'p_platform': platform,
        });
      } catch (_) {
        // Older database without the RPC: fall back to the plain upsert.
        await supabase.from('user_fcm_tokens').upsert(
          {
            'user_id': userId,
            'token': token,
            'platform': platform,
            'updated_at': DateTime.now().toUtc().toIso8601String(),
          },
          onConflict: 'user_id,token',
        );
      }

      // Also update profiles for backward compatibility if column exists
      try {
        await supabase.from('profiles').update({
          'fcm_token': token,
        }).eq('id', userId);
      } catch (_) {
        // Ignore if column doesn't exist yet
      }

      try {
        await _messaging.subscribeToTopic('all_users');
      } catch (_) {}

      _lastToken = token;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FCM token registration error: $e');
      }
    }
  }

  /// Removes this device's push registration for the signed-in user.
  ///
  /// MUST be awaited BEFORE `supabase.auth.signOut()`. The auth stream's
  /// `signedOut` event arrives after the session has been cleared, so a delete
  /// made from there runs as `anon`; the RLS policy then silently refuses it and
  /// the logged-out phone keeps receiving the account's notifications.
  Future<void> unregisterCurrentDevice() async {
    final userId = _currentUserId ?? supabase.auth.currentUser?.id;

    String? token = _lastToken;
    if (token == null || token.isEmpty) {
      try {
        token = await _messaging.getToken();
      } catch (_) {
        token = null;
      }
    }

    if (userId != null && token != null && token.isNotEmpty) {
      try {
        await supabase.rpc('unregister_fcm_token', params: {
          'p_token': token,
        });
      } catch (_) {
        // Older database without the RPC: do the plain delete while the
        // session is still valid so RLS allows it.
        try {
          await supabase
              .from('user_fcm_tokens')
              .delete()
              .eq('user_id', userId)
              .eq('token', token);
        } catch (_) {}
      }

      try {
        await supabase.from('profiles').update({
          'fcm_token': null,
        }).eq('id', userId);
      } catch (_) {}
    }

    // Even if the database write failed, invalidate the device token so FCM
    // cannot deliver to this install any more.
    try {
      await _messaging.unsubscribeFromTopic('all_users');
    } catch (_) {}
    try {
      await _messaging.deleteToken();
    } catch (_) {}

    _lastToken = null;
    _currentUserId = null;
  }

  /// Fallback used when the auth stream reports `signedOut` for a reason the app
  /// did not initiate (for example an expired session). The session is already
  /// gone here, so the database delete may be refused; deleting the Firebase
  /// token still stops delivery to this device.
  Future<void> _clearTokenForUser(String userId) async {
    try {
      String? token;
      try {
        token = await _messaging.getToken();
      } catch (_) {
        token = null;
      }
      if (token != null && token.isNotEmpty) {
        try {
          await supabase
              .from('user_fcm_tokens')
              .delete()
              .eq('user_id', userId)
              .eq('token', token);
        } catch (_) {}
      }
      try {
        await supabase.from('profiles').update({
          'fcm_token': null,
        }).eq('id', userId);
      } catch (_) {}
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FCM token clear error: $e');
      }
    } finally {
      try {
        await _messaging.unsubscribeFromTopic('all_users');
      } catch (_) {}
      try {
        await _messaging.deleteToken();
      } catch (_) {}
    }
  }

  void dispose() {
    _authSub?.cancel();
    _tokenRefreshSub?.cancel();
    _onMessageSub?.cancel();
    _onMessageOpenedSub?.cancel();
    _authSub = null;
    _tokenRefreshSub = null;
    _onMessageSub = null;
    _onMessageOpenedSub = null;
    _initialized = false;
  }
}

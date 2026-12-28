import 'dart:async';
import 'dart:io';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import '../data/push_gateway.dart';
import '../data/instance_store.dart';
import '../data/notification_store.dart';
import '../domain/notifications.dart';
import 'local_notifications.dart';

class PushNotifications {
  PushNotifications._();
  static final instance = PushNotifications._();

  static const _project = String.fromEnvironment('DPLOYGO_FIREBASE_PROJECT_ID');
  static const _sender = String.fromEnvironment('DPLOYGO_FIREBASE_MESSAGING_SENDER_ID');
  static const _apiKey = String.fromEnvironment('DPLOYGO_FIREBASE_API_KEY');
  static const _appId = String.fromEnvironment('DPLOYGO_FIREBASE_APP_ID');

  bool get configured => !kIsWeb && (Platform.isIOS || Platform.isAndroid) &&
      [_project, _sender, _apiKey, _appId].every((v) => v.isNotEmpty);

  bool get supportsCriticalAlerts => configured && Platform.isIOS &&
      const bool.fromEnvironment('DPLOYGO_APNS_CRITICAL_ALERTS');

  bool? _lastCriticalPermission;

  Future<bool> _criticalPermission(FirebaseMessaging messaging) async {
    if (!supportsCriticalAlerts) return false;
    final settings = await messaging.getNotificationSettings();
    return settings.authorizationStatus == AuthorizationStatus.authorized &&
        settings.criticalAlert == AppleNotificationSetting.enabled;
  }

  Future<void> refreshDevice(PushGateway gateway, GatewayDevice device,
      String token) async {
    final allowed = supportsCriticalAlerts && await _criticalPermission(await _init());
    await gateway.refresh(device, token, appleCritical: allowed);
    _lastCriticalPermission = allowed;
  }

  Future<bool> syncCriticalAlerts({bool request = false}) async {
    if (!supportsCriticalAlerts) return false;
    final gateway = PushGateway();
    final device = await const PushRegistrationStore().device(gateway);
    if (device == null) return false;
    final messaging = await _init();
    if (request) await messaging.requestPermission(criticalAlert: true);
    final allowed = await _criticalPermission(messaging);
    if (request || allowed != _lastCriticalPermission) {
      final token = await messaging.getToken().timeout(const Duration(seconds: 10));
      if (token == null || token.isEmpty) {
        throw const PushSetupException('No device push token. Retry push setup.');
      }
      await gateway.refresh(device, token, appleCritical: allowed);
      _lastCriticalPermission = allowed;
    }
    return allowed;
  }

  Future<bool> hasActiveDelivery(String instanceId) async {
    if (!configured) return false;
    try {
      final gateway = PushGateway();
      const store = PushRegistrationStore();
      final sub = await store.subscription(gateway, instanceId);
      if (sub == null || !sub.installed) return false;
      gateway.validateSubscription(sub);
      return await store.device(gateway) != null;
    } catch (_) {
      // Keep local alerts available when registration cannot be loaded.
      return false;
    }
  }

  Future<FirebaseMessaging>? _initializing;
  StreamSubscription<String>? _refresh;
  StreamSubscription<RemoteMessage>? _opened;
  StreamSubscription<RemoteMessage>? _foreground;
  final _taps = StreamController<void>.broadcast();
  Stream<void> get taps => _taps.stream;
  final _history = StreamController<String>.broadcast();
  Stream<String> get history => _history.stream;

  Future<FirebaseMessaging> _init() {
    if (!configured) {
      return Future.error(const PushSetupException('Push is not configured in this build. Polling remains available.'));
    }
    return _initializing ??= _initialize().catchError((Object error) {
      _initializing = null;
      throw const PushSetupException('Push services unavailable. Polling still works.');
    });
  }

  Future<FirebaseMessaging> _initialize() async {
    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp(options: const FirebaseOptions(
        apiKey: _apiKey, appId: _appId, messagingSenderId: _sender, projectId: _project,
      ));
    }
    return FirebaseMessaging.instance;
  }

  Future<String> requestToken() async {
    final messaging = await _init().timeout(const Duration(seconds: 10));
    try {
      final permission = await messaging.requestPermission();
      if (permission.authorizationStatus != AuthorizationStatus.authorized &&
          permission.authorizationStatus != AuthorizationStatus.provisional) {
        throw const PushSetupException('Allow notifications in system settings first.');
      }
      await LocalNotificationService.instance.preparePushChannels();
      await messaging.setAutoInitEnabled(true);
      if (Platform.isIOS) {
        for (var i = 0; i < 10 && await messaging.getAPNSToken() == null; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 500));
        }
      }
      final token = await messaging.getToken().timeout(const Duration(seconds: 10));
      if (token == null || token.isEmpty) throw const PushSetupException('No device push token. Check app provisioning.');
      return token;
    } on PushSetupException {
      rethrow;
    } catch (_) {
      throw const PushSetupException('Could not register for push. Polling still works.');
    }
  }

  Future<void> disable() async {
    if (!configured) return;
    try {
      final messaging = await _init().timeout(const Duration(seconds: 5));
      await messaging.setAutoInitEnabled(false);
      await messaging.deleteToken().timeout(const Duration(seconds: 5));
    } catch (_) {
      // The gateway's scoped delivery revocation is authoritative.
    }
  }

  /// Startup opt-in check runs after rendering and is isolated from browsing.
  Future<void>? _restoring;

  Future<void> restore() => _restoring ??=
      _restore().whenComplete(() => _restoring = null);

  Future<void> _restore() async {
    if (!configured) return;
    try {
      final gateway = PushGateway();
      const store = PushRegistrationStore();
      final device = await store.device(gateway);
      if (device == null) return;
      final messaging = await _init().timeout(const Duration(seconds: 10));
      await LocalNotificationService.instance.preparePushChannels();
      await messaging.setAutoInitEnabled(true);
      await messaging.setForegroundNotificationPresentationOptions(alert: true, badge: true, sound: true);
      _refresh ??= messaging.onTokenRefresh.listen((token) async {
        try {
          final current = await store.device(gateway);
          if (current != null) await refreshDevice(gateway, current, token);
        } catch (_) {}
      });
      _opened ??= FirebaseMessaging.onMessageOpenedApp.listen((message) async {
        if (await _record(message, gateway, show: false)) _taps.add(null);
      });
      _foreground ??= FirebaseMessaging.onMessage.listen((message) async {
        await _record(message, gateway, show: Platform.isAndroid);
      });
      final initial = await messaging.getInitialMessage();
      if (initial != null) {
        if (await _record(initial, gateway, show: false)) _taps.add(null);
      }
      if (Platform.isIOS) {
        for (var i = 0; i < 10 && await messaging.getAPNSToken() == null; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 500));
        }
      }
      final token = await messaging.getToken().timeout(const Duration(seconds: 8));
      if ((await store.device(gateway))?.id != device.id) return;
      if (token == null || token.isEmpty) return;
      try {
        await refreshDevice(gateway, device, token);
      } on StalePushToken {
        // Only rotate a cached token explicitly rejected by FCM.
        if (await messaging.getToken() != token ||
            (await store.device(gateway))?.id != device.id) return;
        await messaging.deleteToken().timeout(const Duration(seconds: 8));
        final fresh = await messaging.getToken().timeout(const Duration(seconds: 10));
        if (fresh != null && fresh.isNotEmpty && fresh != token &&
            (await store.device(gateway))?.id == device.id) {
          await refreshDevice(gateway, device, fresh);
        }
      }
    } catch (_) {
      // Unconfigured, offline, or revoked gateways cannot prevent launch.
    }
  }

  Future<bool> _record(RemoteMessage message, PushGateway gateway, {required bool show}) async {
    try {
      final subscription = message.data['subscriptionId'];
      if (subscription is! String || subscription.isEmpty) return false;
      const store = PushRegistrationStore();
      final profiles = await const InstanceStore().load();
      for (final profile in profiles) {
        final pairing = await store.subscription(gateway, profile.id);
        if (pairing?.id != subscription) continue;
        final status = message.data['status'];
        final now = DateTime.now();
        final event = NotificationEvent(
          id: 'push-${message.messageId ?? now.microsecondsSinceEpoch}',
          instanceId: profile.id,
          deploymentId: '',
          kind: status == 'error' || status == 'failed' || status == 'alert' ? NotificationEventKind.failed : NotificationEventKind.succeeded,
          title: message.notification?.title ?? 'Dokploy notification',
          body: message.notification?.body ?? 'An event was received.',
          createdAt: now,
          route: '/notifications',
        );
        const notifications = NotificationStore();
        final existing = await notifications.history(instanceId: profile.id);
        if (!existing.any((item) => item.id == event.id)) {
          await notifications.add(event);
          _history.add(profile.id);
          if (show) {
            await LocalNotificationService.instance.show(event,
            critical: message.data['critical'] == 'true');
          }
        }
        return true;
      }
    } catch (_) {
      // Push messages cannot crash the app or open arbitrary routes.
    }
    return false;
  }
}

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'core/local_notifications.dart';
import 'core/appearance.dart';
import 'core/live_data_coordinator.dart';
import 'core/notification_coordinator.dart';
import 'core/providers.dart';
import 'core/push_notifications.dart';
import 'core/router.dart';
import 'core/theme.dart';

class DokployMobileApp extends ConsumerStatefulWidget {
  const DokployMobileApp({super.key});

  @override
  ConsumerState<DokployMobileApp> createState() => _DokployMobileAppState();
}

class _DokployMobileAppState extends ConsumerState<DokployMobileApp> {
  AppLifecycleListener? _permissionListener;
  late final NotificationCoordinator _coordinator;
  late final LiveDataCoordinator _liveData;
  StreamSubscription<String>? _routeSubscription;
  StreamSubscription<void>? _pushTap;
  StreamSubscription<String>? _pushHistory;

  void _openNotification(String route) {
    if (!mounted || router.state.uri.toString() == route) return;
    unawaited(router.push<void>(route));
  }

  @override
  void initState() {
    super.initState();
    if (PushNotifications.instance.supportsCriticalAlerts) {
      _permissionListener = AppLifecycleListener(onResume: () async {
        try {
          await PushNotifications.instance.syncCriticalAlerts();
        } catch (_) {
          // Retry changes to iOS notification settings on the next resume.
        }
      });
    }
    _coordinator = NotificationCoordinator(
      store: ref.read(notificationStoreProvider),
      notifications: LocalNotificationService.instance,
      hasActiveDelivery: PushNotifications.instance.hasActiveDelivery,
      onHistoryChanged: () {
        final id = ref.read(currentInstanceProvider).id;
        ref.invalidate(notificationHistoryProvider(id));
      },
    )..start();
    _liveData = LiveDataCoordinator(
      onRefresh: ({required includeInfrastructure}) {
        if (!mounted) return;
        ref.invalidate(dashboardProvider);
        ref.invalidate(servicesProvider);
        ref.invalidate(deploymentsProvider);
        ref.invalidate(serviceDetailProvider);
        ref.invalidate(traefikRequestsProvider);
        if (includeInfrastructure) ref.invalidate(serversProvider);
      },
    )..start();
    _routeSubscription =
        LocalNotificationService.instance.routes.listen(_openNotification);
    _pushHistory = PushNotifications.instance.history.listen((id) {
      if (mounted) ref.invalidate(notificationHistoryProvider(id));
    });
    _pushTap = PushNotifications.instance.taps.listen((_) {
      _openNotification('/notifications');
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(PushNotifications.instance.restore());
      final initialRoute = LocalNotificationService.instance.takeInitialRoute();
      if (initialRoute != null) _openNotification(initialRoute);
    });
  }

  @override
  void dispose() {
    _permissionListener?.dispose();
    _routeSubscription?.cancel();
    _pushTap?.cancel();
    _pushHistory?.cancel();
    _coordinator.dispose();
    _liveData.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp.router(
        title: 'DployGo',
        debugShowCheckedModeBanner: false,
        theme: DokployTheme.light,
        darkTheme: DokployTheme.dark,
        themeMode: ref.watch(themeModeProvider),
        routerConfig: router,
        builder: (context, child) => _RuntimeCoordinator(
          notificationCoordinator: _coordinator,
          liveDataCoordinator: _liveData,
          child: child ?? const SizedBox.shrink(),
        ),
      );
}

/// Keeps runtime services reactive without rebuilding [MaterialApp.router].
/// Rebuilding the root router while a modal route is dismissing can deactivate
/// inherited widgets before the modal has released its dependencies.
class _RuntimeCoordinator extends ConsumerWidget {
  const _RuntimeCoordinator({
    required this.notificationCoordinator,
    required this.liveDataCoordinator,
    required this.child,
  });

  final NotificationCoordinator notificationCoordinator;
  final LiveDataCoordinator liveDataCoordinator;
  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final instance = ref.watch(currentInstanceProvider);
    final repository = ref.watch(repositoryProvider);
    final preferences =
        ref.watch(notificationPreferencesProvider(instance.id)).valueOrNull;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!context.mounted) return;
      liveDataCoordinator.configure(enabled: !instance.demo);
      if (preferences != null) {
        notificationCoordinator.configure(
          repository: repository,
          instance: instance,
          preferences: preferences,
        );
      }
    });
    return child;
  }
}

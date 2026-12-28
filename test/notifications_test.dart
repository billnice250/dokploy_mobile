import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:dokploy_mobile/core/local_notifications.dart';
import 'package:dokploy_mobile/data/notification_store.dart';
import 'package:dokploy_mobile/data/repository.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:dokploy_mobile/core/notification_coordinator.dart';
import 'package:dokploy_mobile/domain/models.dart';
import 'package:dokploy_mobile/domain/notifications.dart';
import 'package:flutter_test/flutter_test.dart';

class _Deployments extends Fake implements DokployRepository {
  HealthState status = HealthState.failed;

  @override
  Future<List<DeploymentModel>> deployments() async => [
        DeploymentModel(
          id: 'd1',
          service: 'api',
          status: status,
          createdAt: DateTime(2026),
        ),
      ];
}

class _Alerts extends Fake implements LocalNotificationService {
  int shown = 0;

  @override
  Future<void> show(NotificationEvent event, {bool critical = false}) async {
    shown++;
  }
}

void main() {
  testWidgets('migrates alert preferences once and respects reset', (_) async {
    FlutterSecureStorage.setMockInitialValues({});
    const key = 'notification.preferences.prod';
    SharedPreferences.setMockInitialValues(
        {key: '{"enabled":true,"pollSeconds":300}'});
    const store = NotificationStore();
    expect((await store.preferences('prod')).enabled, isTrue);
    expect((await SharedPreferences.getInstance()).containsKey(key), isFalse);
    expect((await store.preferences('prod')).pollSeconds, 300);
    expect((await store.preferences('other')).enabled, isFalse);
    await store.clearPreferences('prod');
    expect((await store.preferences('prod')).enabled, isFalse);
  });

  testWidgets('push suppresses local alerts without replay on disconnect',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    const store = NotificationStore();
    await store.saveDeploymentSnapshot('prod', {'d1': 'deploying'});
    final alerts = _Alerts();
    final repository = _Deployments();
    var push = true;
    final coordinator = NotificationCoordinator(
      store: store,
      notifications: alerts,
      hasActiveDelivery: (id) async => push && id == 'prod',
      onHistoryChanged: () {},
    );
    coordinator.configure(
      repository: repository,
      instance: const DokployInstance(
          id: 'prod', name: 'Prod', baseUrl: 'https://example.org'),
      preferences: const NotificationPreferences(enabled: true),
    );
    await tester.pump();
    expect(await store.deploymentSnapshot('prod'), {'d1': 'failed'});
    expect(await store.history(instanceId: 'prod'), isEmpty);
    expect(alerts.shown, 0);
    push = false;
    await tester.pump(const Duration(minutes: 1));
    expect(alerts.shown, 0);
    repository.status = HealthState.healthy;
    await tester.pump(const Duration(minutes: 1));
    expect(alerts.shown, 1);
    expect(await store.history(instanceId: 'prod'), hasLength(1));
    coordinator.dispose();
  });

  group('quiet hours', () {
    test('supports a range that crosses midnight', () {
      const preferences = NotificationPreferences(
        quietHoursEnabled: true,
        quietStartMinutes: 22 * 60,
        quietEndMinutes: 7 * 60,
      );

      expect(preferences.isQuietAt(DateTime(2026, 8, 15, 23)), isTrue);
      expect(preferences.isQuietAt(DateTime(2026, 8, 15, 6, 59)), isTrue);
      expect(preferences.isQuietAt(DateTime(2026, 8, 15, 12)), isFalse);
    });
  });

  group('deployment transitions', () {
    test('creates a deep-linked failure event', () {
      final now = DateTime(2026, 8, 15, 10);
      final event = DeploymentTransitionDetector.eventFor(
        deployment: DeploymentModel(
          id: 'deploy/123',
          service: 'api',
          status: HealthState.failed,
          createdAt: now,
          errorMessage: 'Build exited with code 1',
        ),
        previousStatus: HealthState.deploying.name,
        instanceId: 'prod',
        now: now,
      );

      expect(event?.kind, NotificationEventKind.failed);
      expect(event?.route, '/deployment/deploy%2F123');
      expect(event?.body, contains('Build exited'));
    });

    test('ignores states that are not alertable', () {
      final event = DeploymentTransitionDetector.eventFor(
        deployment: DeploymentModel(
          id: 'd1',
          service: 'web',
          status: HealthState.stopped,
          createdAt: DateTime(2026),
        ),
        previousStatus: HealthState.healthy.name,
        instanceId: 'prod',
        now: DateTime(2026),
      );

      expect(event, isNull);
    });
  });
}

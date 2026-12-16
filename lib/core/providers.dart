import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/instance_store.dart';
import '../data/dokploy_api.dart';
import '../data/mock_repository.dart';
import '../data/notification_store.dart';
import '../data/repository.dart';
import '../domain/dokploy_update.dart';
import '../domain/models.dart';
import '../domain/notifications.dart';

const demoInstance = DokployInstance(
  id: 'demo',
  name: 'Demo Infrastructure',
  baseUrl: 'demo://local',
  version: 'demo',
  demo: true,
);

final instanceStoreProvider =
    Provider<InstanceStore>((ref) => const InstanceStore());
final instanceConnectionProbeProvider =
    Provider<Future<void> Function(DokployApi api)>(
  (ref) => (api) async => api.projects(),
);
final instancesProvider = FutureProvider<List<DokployInstance>>(
  (ref) => ref.watch(instanceStoreProvider).load(),
);
final repositoryProvider = StateProvider<DokployRepository>(
  (ref) => MockDokployRepository(),
);
final currentInstanceProvider = StateProvider<DokployInstance>(
  (ref) => demoInstance,
);
final capabilitiesProvider = FutureProvider<CapabilitySet>(
  (ref) => ref.watch(repositoryProvider).capabilities(),
);
final dokployUpdateProvider = FutureProvider<DokployUpdate>((ref) {
  final instance = ref.watch(currentInstanceProvider);
  final repository = ref.watch(repositoryProvider);
  if (instance.demo) return const DokployUpdate();
  return repository.dokployUpdate();
});

final pendingDokployUpgradesProvider =
    StateProvider<Map<String, DokployVersion>>((ref) => const {});

String dokployUpdateInstanceKey(DokployInstance instance) {
  final uri = Uri.tryParse(instance.baseUrl.trim());
  return uri != null &&
          uri.host.isNotEmpty &&
          (uri.scheme == 'https' || uri.scheme == 'http')
      ? uri.origin
      : instance.id;
}

final dashboardProvider = FutureProvider(
  (ref) => ref.watch(repositoryProvider).dashboard(),
);
final projectsProvider = FutureProvider(
  (ref) => ref.watch(repositoryProvider).projects(),
);
final servicesProvider = FutureProvider(
  (ref) => ref.watch(repositoryProvider).services(),
);
final serviceDetailProvider = FutureProvider.family<ServiceModel, ServiceModel>(
  (ref, service) => ref.watch(repositoryProvider).serviceDetails(service),
);
final deploymentsProvider = FutureProvider(
  (ref) => ref.watch(repositoryProvider).deployments(),
);
final serversProvider = FutureProvider(
  (ref) => ref.watch(repositoryProvider).servers(),
);
final liveControlPlaneMetricsProvider = StreamProvider.autoDispose(
  (ref) => ref.watch(repositoryProvider).watchControlPlaneMetrics(),
);
final liveServiceMetricsProvider =
    StreamProvider.autoDispose.family<ServiceModel, ServiceModel>(
  (ref, service) => ref.watch(repositoryProvider).watchServiceMetrics(service),
);
final serviceContainersProvider =
    FutureProvider.autoDispose.family<List<ContainerInstance>, ServiceModel>(
  (ref, service) => ref.watch(repositoryProvider).containers(service),
);
final traefikRequestsProvider = FutureProvider(
  (ref) => ref.watch(repositoryProvider).traefikRequests(),
);
final backupHealthProvider = FutureProvider.autoDispose(
  (ref) => ref.watch(repositoryProvider).backupHealth(),
);
final schedulesProvider = FutureProvider(
  (ref) => ref.watch(repositoryProvider).schedules(),
);
final domainsProvider = FutureProvider(
  (ref) => ref.watch(repositoryProvider).domains(),
);

final notificationStoreProvider =
    Provider<NotificationStore>((ref) => const NotificationStore());
final notificationPreferencesProvider =
    FutureProvider.family<NotificationPreferences, String>(
  (ref, instanceId) =>
      ref.watch(notificationStoreProvider).preferences(instanceId),
);
final notificationHistoryProvider =
    FutureProvider.family<List<NotificationEvent>, String>(
  (ref, instanceId) =>
      ref.watch(notificationStoreProvider).history(instanceId: instanceId),
);

import '../domain/dokploy_update.dart';
import '../domain/models.dart';
import '../domain/terminal_session.dart';

abstract interface class DokployRepository {
  Future<DokployUpdate> dokployUpdate();
  Future<void> upgradeDokploy();
  Future<ServerDiagnostics> serverDiagnostics({String? serverId});
  Future<Map<String, dynamic>> serverSecurity(String serverId);
  Future<List<ContainerInstance>> serverContainers({String? serverId});
  Future<void> containerAction(String id, ContainerAction action,
      {String? serverId});
  Future<TerminalSession> openTerminal(
      {String? serverId,
      String? containerId,
      String? serviceId,
      String username = 'root',
      int port = 22});
  Future<CapabilitySet> capabilities();
  Future<DashboardSnapshot> dashboard();
  Future<List<ProjectModel>> projects();
  Future<List<ServiceModel>> services();
  Future<ServiceModel> serviceDetails(ServiceModel service);
  Future<Map<String, dynamic>> networkSettings(ServiceModel service);
  Future<Map<String, dynamic>> databaseSettings(ServiceModel service);
  Future<String> composePreview(ServiceModel service);
  Future<List<DeploymentModel>> deployments();
  Future<List<ServerModel>> servers();
  Future<BackupHealth> backupHealth();
  Future<List<ScheduleModel>> schedules();
  Future<List<DomainModel>> domains();
  Future<TraefikRequestPage> traefikRequests({int limit = 200});
  Stream<ServerModel> watchControlPlaneMetrics();
  Stream<ServiceModel> watchServiceMetrics(ServiceModel service);
  Future<List<ContainerInstance>> containers(ServiceModel service);
  Stream<List<String>> watchContainerLogs(
    ServiceModel service,
    ContainerInstance container, {
    int tail = 200,
  });
  Future<List<String>> logs(ServiceModel service, {int tail = 200});
  Future<List<String>> deploymentLogs(String deploymentId, {int tail = 500});
  Future<void> start(ServiceModel service);
  Future<void> stop(ServiceModel service);
  Future<void> restart(ServiceModel service);
  Future<void> redeploy(ServiceModel service);
  Future<ServiceEnvironment> environment(ServiceModel service);
  Future<void> saveEnvironment(
    ServiceModel service,
    ServiceEnvironment environment,
  );
  Future<DeploymentRollback?> rollbackTarget(
      String applicationId, String failedDeploymentId);
  Future<void> rollbackDeployment(DeploymentRollback target);
  Future<void> cancelDeployment(String deploymentId);
  Future<void> setupMonitoring({String? serverId});
  Future<void> pruneDocker({String? serverId});
}

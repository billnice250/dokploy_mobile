import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'dokploy_api.dart';
import 'repository.dart';
import '../domain/terminal_session.dart';
import '../domain/failures.dart';
import '../domain/dokploy_update.dart';
import '../domain/models.dart';

class RealDokployRepository implements DokployRepository {
  RealDokployRepository(this.api);
  final DokployApi api;
  Future<CapabilitySet>? _capabilitiesRequest;
  Future<dynamic>? _projectsRequest;
  dynamic _projectsCache;
  DateTime? _projectsCachedAt;
  Future<List<DeploymentModel>>? _deploymentsRequest;

  @override
  Future<DokployUpdate> dokployUpdate() async {
    final installed = DokployVersion.parse(await api.installedDokployVersion());
    final dynamic status;
    try {
      status = await api.dokployUpdateStatus();
    } on DokployFailure {
      return DokployUpdate(installed: installed);
    }
    return DokployUpdate(
      installed: installed,
      latest: DokployVersion.parse(
        status is Map ? status['latestVersion'] : null,
      ),
      offered: status is Map && status['updateAvailable'] == true,
    );
  }

  @override
  Future<void> upgradeDokploy() async {
    if (await api.requestDokployUpgrade() != true) {
      throw const DokployFailure(
        kind: DokployFailureKind.unknown,
        operation: 'Dokploy upgrade',
        message: 'Dokploy did not acknowledge the upgrade request.',
      );
    }
  }

  @override
  Future<ServerDiagnostics> serverDiagnostics({String? serverId}) async {
    final raw = await api.serverDiagnostics(serverId: serverId);
    if (raw is! Map || raw['error'] != null) {
      throw const DokployFailure(
        kind: DokployFailureKind.server,
        operation: 'server health',
        message: 'Server diagnostics are unavailable.',
      );
    }
    num? value(String group, String key) {
      final section = raw[group];
      if (section is! Map) return null;
      final result = num.tryParse('${section[key]}');
      return result != null && result.isFinite && result >= 0 ? result : null;
    }

    return ServerDiagnostics(
      cpuCount: value('resources', 'cpuCount'),
      containers: value('containers', 'containerCount'),
      services: value('containers', 'serviceCount'),
      networks: value('dockerNetworks', 'count'),
      memoryUsed: value('resources', 'memUsedBytes'),
      memoryTotal: value('resources', 'memTotalBytes'),
      diskUsed: value('disk', 'usedBytes'),
      diskTotal: value('disk', 'totalBytes'),
    );
  }

  @override
  Future<Map<String, dynamic>> serverSecurity(String serverId) async {
    if (!(await capabilities()).servers) {
      throw _unsupported('server.security');
    }
    final raw = await api.serverSecurity(serverId);
    if (raw is! Map) {
      throw const DokployFailure(
        kind: DokployFailureKind.server,
        operation: 'server security',
        message: 'Server security status is unavailable.',
      );
    }
    // Return a detached, shallow copy. The UI renders scalar security state;
    // it never persists this potentially sensitive operational response.
    return Map<String, dynamic>.from(raw);
  }

  @override
  Future<List<ContainerInstance>> serverContainers({String? serverId}) async {
    final raw = await api.serverContainers(serverId: serverId);
    if (raw == null) {
      throw const DokployFailure(
        kind: DokployFailureKind.server,
        operation: 'containers',
        message: 'Container inventory is unavailable.',
      );
    }
    return _list(raw)
        .whereType<Map>()
        .map(
          (item) => ContainerInstance(
            id: _s(item, ['containerId', 'Id', 'id']),
            name: _s(item, ['name', 'Name'], 'Container'),
            state: _s(item, ['state', 'State'], 'unknown'),
            runType: 'native',
            image: _s(item, ['image', 'Image']),
            ports: _s(item, ['ports', 'Ports']),
            status: _s(item, ['status', 'Status']),
          ),
        )
        .where((item) => item.id.isNotEmpty)
        .toList();
  }

  @override
  Future<void> containerAction(
    String id,
    ContainerAction action, {
    String? serverId,
  }) =>
      api.containerAction(id, action, serverId: serverId);

  @override
  Future<TerminalSession> openTerminal({
    String? serverId,
    String? containerId,
    String? serviceId,
    String username = 'root',
    int port = 22,
  }) =>
      api.openTerminal(
        serverId: serverId,
        containerId: containerId,
        serviceId: serviceId,
        username: username,
        port: port,
      );

  @override
  Future<CapabilitySet> capabilities() =>
      _capabilitiesRequest ??= _loadCapabilities();

  Future<CapabilitySet> _loadCapabilities() async {
    try {
      final raw = await api.permissions();
      if (raw is! Map) return CapabilitySet.core;
      bool allowed(String resource, String action) {
        final permissions = raw[resource];
        return permissions is Map && permissions[action] == true;
      }

      final serviceRead = allowed('service', 'read');
      final backupRead = allowed('backup', 'read');
      return CapabilitySet(
        logs: serviceRead && allowed('logs', 'read'),
        deployments: allowed('deployment', 'read'),
        cancelDeployments: allowed('deployment', 'cancel'),
        lifecycle: allowed('deployment', 'create'),
        compose: serviceRead,
        metrics: allowed('monitoring', 'read'),
        servers: allowed('server', 'read'),
        backups: serviceRead && backupRead,
        schedules: serviceRead,
        domains: serviceRead,
        databases: serviceRead,
        traefikRequests: serviceRead,
      );
    } on DokployFailure {
      // Older/changed Dokploy versions may not expose this endpoint to API
      // keys. Keep only project-derived, read-only capabilities in that case.
      return CapabilitySet.core;
    }
  }

  List<dynamic> _list(dynamic data) {
    if (data is List) return data;
    if (data is Map) {
      for (final key in [
        'data',
        'items',
        'projects',
        'deployments',
        'backups',
        'volumeBackups',
        'servers',
        'schedules',
        'domains',
      ]) {
        final value = data[key];
        if (value is List) return value;
      }
    }
    return const [];
  }

  String _s(Map m, List<String> keys, [String fallback = '']) {
    for (final k in keys) {
      if (m[k] != null) return '${m[k]}';
    }
    return fallback;
  }

  double _d(dynamic value) {
    if (value is num) return value.toDouble();
    final text = '$value'.trim().replaceAll(',', '.');
    var token = '';
    var hasDigit = false;
    var hasDecimal = false;
    for (final codeUnit in text.codeUnits) {
      final isDigit = codeUnit >= 48 && codeUnit <= 57;
      if (isDigit) {
        token += String.fromCharCode(codeUnit);
        hasDigit = true;
        continue;
      }
      if (codeUnit == 45 && token.isEmpty) {
        token = '-';
        continue;
      }
      if (codeUnit == 46 && !hasDecimal) {
        token = switch (token) {
          '' => '0.',
          '-' => '-0.',
          _ => '$token.',
        };
        hasDecimal = true;
        continue;
      }
      if (hasDigit) break;
      token = '';
      hasDecimal = false;
    }
    return double.tryParse(token) ?? 0;
  }

  HealthState _state(dynamic v) {
    final s = '$v'.toLowerCase();
    if (s.contains('run') ||
        s.contains('done') ||
        s.contains('success') ||
        s == 'active') {
      return HealthState.healthy;
    }
    if (s.contains('deploy') || s.contains('queue') || s.contains('progress')) {
      return HealthState.deploying;
    }
    if (s.contains('fail') || s.contains('error')) return HealthState.failed;
    if (s.contains('stop') || s.contains('idle') || s == 'inactive') {
      return HealthState.stopped;
    }
    return HealthState.unknown;
  }

  HealthState _deploymentState(dynamic value) {
    final status = '$value'.toLowerCase();
    if (status.contains('run') ||
        status.contains('deploy') ||
        status.contains('queue') ||
        status.contains('progress') ||
        status.contains('pending')) {
      return HealthState.deploying;
    }
    if (status.contains('done') ||
        status.contains('success') ||
        status.contains('complete')) {
      return HealthState.healthy;
    }
    if (status.contains('fail') || status.contains('error')) {
      return HealthState.failed;
    }
    if (status.contains('cancel') || status.contains('stop')) {
      return HealthState.stopped;
    }
    return HealthState.unknown;
  }

  HealthState _serviceState(dynamic value) {
    final status = '$value'.toLowerCase();
    if (status.contains('restart')) return HealthState.restarting;
    // applicationStatus/composeStatus describe the deployment operation, not
    // Docker health. Dokploy uses `running` while that operation is active.
    if (status.contains('run') ||
        status.contains('deploy') ||
        status.contains('queue') ||
        status.contains('progress') ||
        status.contains('pending')) {
      return HealthState.deploying;
    }
    if (status.contains('done') ||
        status.contains('success') ||
        status.contains('complete') ||
        status == 'active' ||
        status.contains('healthy')) {
      return HealthState.healthy;
    }
    if (status.contains('fail') || status.contains('error')) {
      return HealthState.failed;
    }
    if (status.contains('stop') ||
        status.contains('idle') ||
        status == 'inactive') {
      return HealthState.stopped;
    }
    return HealthState.unknown;
  }

  @override
  Future<List<ProjectModel>> projects() async =>
      _list(await _projectHierarchy()).whereType<Map>().map((project) {
        final environments = _listAt(project, 'environments');
        final serviceCount = environments.fold<int>(
          0,
          (count, environment) =>
              count +
              _serviceCollectionKeys.fold<int>(
                0,
                (total, key) => total + _listAt(environment, key).length,
              ),
        );
        return ProjectModel(
          id: _s(project, ['projectId', 'id']),
          name: _s(project, ['name'], 'Unnamed'),
          description: _s(project, ['description']),
          environmentCount: environments.length,
          serviceCount: serviceCount,
        );
      }).toList();

  Future<dynamic> _projectHierarchy() {
    final cachedAt = _projectsCachedAt;
    if (_projectsCache != null &&
        cachedAt != null &&
        DateTime.now().difference(cachedAt) < const Duration(seconds: 5)) {
      return Future.value(_projectsCache);
    }
    return _projectsRequest ??= _loadProjectHierarchy();
  }

  Future<dynamic> _loadProjectHierarchy() async {
    try {
      final value = await api.projects();
      _projectsCache = value;
      _projectsCachedAt = DateTime.now();
      return value;
    } finally {
      _projectsRequest = null;
    }
  }

  @override
  Future<List<DeploymentModel>> deployments() =>
      _deploymentsRequest ??= _loadDeployments();

  Future<List<DeploymentModel>> _loadDeployments() async {
    try {
      if (!(await capabilities()).deployments) return const [];
      return _list(await api.deploymentsCentralized()).whereType<Map>().map((
        m,
      ) {
        final startedAt = DateTime.tryParse(_s(m, ['startedAt']));
        final finishedAt = DateTime.tryParse(_s(m, ['finishedAt']));
        final duration = startedAt == null
            ? 0
            : (finishedAt ?? DateTime.now()).difference(startedAt).inSeconds;
        return DeploymentModel(
          id: _s(m, ['deploymentId', 'id']),
          service: _deploymentService(m),
          serviceId: _deploymentServiceId(m),
          applicationId: _s(
            m,
            ['applicationId'],
            m['application'] is Map
                ? _s(m['application'] as Map, ['applicationId'])
                : '',
          ),
          status: _deploymentState(m['status']),
          createdAt: DateTime.tryParse(_s(m, ['createdAt'])) ?? DateTime.now(),
          startedAt: startedAt,
          finishedAt: finishedAt,
          durationSeconds: duration < 0 ? 0 : duration,
          commit: _s(m, ['commit', 'commitSha']),
          branch: _s(m, ['branch'], 'main'),
          title: _s(m, ['title', 'trigger']),
          errorMessage: _s(m, ['errorMessage', 'error']),
          message: _s(m, ['description', 'message']),
        );
      }).toList();
    } finally {
      _deploymentsRequest = null;
    }
  }

  @override
  Future<List<ServerModel>> servers() async {
    if (!(await capabilities()).servers) return const [];
    try {
      final rawServers = _list(await api.servers()).whereType<Map>().toList();
      final servers = await Future.wait(
        rawServers.map((server) => _serverWithMetrics(server)),
      );
      final controlPlane = await _controlPlaneMetrics();
      if (controlPlane != null &&
          !servers.any((server) => server.host == controlPlane.host)) {
        return [controlPlane, ...servers];
      }
      return servers;
    } on DokployFailure catch (failure) {
      // Server inventory is an administrative capability. A token can be valid
      // for projects/deployments while Dokploy returns 401/403 for server.all.
      if (_isUnavailableCapability(failure)) return const [];
      rethrow;
    }
  }

  Future<ServerModel> _serverWithMetrics(Map raw) async {
    final host = _s(raw, ['ipAddress', 'host', 'hostname']);
    final base = ServerModel(
      id: _s(raw, ['serverId', 'id']),
      name: _s(raw, ['name'], 'Server'),
      host: host,
      status: _state(raw['serverStatus'] ?? raw['status']),
      cpu: 0,
      memory: 0,
      disk: 0,
      metricsAvailable: false,
      monitoringConfigured: false,
    );
    if (raw['metricsConfig'] == null &&
        base.id.isNotEmpty &&
        (await capabilities()).metrics) {
      return _agentOrHealth(base, serverId: base.id);
    }
    if (host.isEmpty) return base;
    final config = _mapAt(_mapAt(raw, 'metricsConfig'), 'server');
    final token = _s(config, ['token']);
    final port = int.tryParse(_s(config, ['port'])) ?? 4500;
    if (token.isNotEmpty) {
      final url = Uri(scheme: 'http', host: host, port: port, path: '/metrics');
      final monitored = await _loadServerMetrics(
        base.copyWith(monitoringConfigured: true),
        url.toString(),
        token,
      );
      if (monitored.metricsAvailable) return monitored;
    }
    return _serverHealthFallback(base, serverId: base.id);
  }

  Future<ServerModel> _agentOrHealth(
    ServerModel base, {
    String? serverId,
  }) async {
    try {
      final data = await api.agentMetrics(serverId: serverId);
      if (data is Map) {
        final ip = _s(data, ['ip']);
        base = base.copyWith(
          host: serverId == null && ip.isNotEmpty ? ip : base.host,
          monitoringConfigured: data['enabled'] == true,
        );
        final points = data['points'];
        final point =
            points is List ? points.whereType<Map>().lastOrNull : null;
        if (point != null && point['cpu'] != null) {
          const gib = 1024 * 1024 * 1024;
          final ram = _d(point['memTotal']);
          final disk = _d(point['diskTotal']);
          if (ram > 0 &&
              disk > 0 &&
              point['memUsed'] != null &&
              point['diskUsed'] != null) {
            return base.copyWith(
              cpu: _d(point['cpu']),
              memory: _d(point['memUsed']) / ram * 100,
              memoryUsedGb: _d(point['memUsed']) / gib,
              memoryTotalGb: ram / gib,
              disk: _d(point['diskUsed']) / disk * 100,
              diskTotalGb: disk / gib,
              uptimeSeconds: _d(point['uptime']).round(),
              networkInKbps: _d(point['netRx']) / 1024,
              networkOutKbps: _d(point['netTx']) / 1024,
              metricsAvailable: true,
            );
          }
        }
      }
    } on DokployFailure {
      // Agent access is independent of Docker health access.
    }
    if (serverId == null) {
      final free = await _freeHostMetrics(base);
      if (free.metricsAvailable) return free;
    }
    return _serverHealthFallback(base, serverId: serverId);
  }

  Future<ServerModel?> _controlPlaneMetrics() async {
    const local = ServerModel(
      id: 'dokploy-control-plane',
      name: 'Dokploy host',
      host: 'local',
      status: HealthState.unknown,
      cpu: 0,
      memory: 0,
      disk: 0,
      metricsAvailable: false,
      monitoringConfigured: false,
    );
    try {
      final raw = await api.metricsConfig();
      if (raw is! Map || raw.isEmpty) return null;
      if (raw.containsKey('enabled') && !raw.containsKey('metricsConfig')) {
        return _agentOrHealth(
          local.copyWith(monitoringConfigured: raw['enabled'] == true),
        );
      }
      final config = _mapAt(_mapAt(raw, 'metricsConfig'), 'server');
      final token = _s(config, ['token']);
      final host = _s(raw, ['serverIp'], 'localhost');
      final port = int.tryParse(_s(config, ['port'])) ?? 4500;
      final base = ServerModel(
        id: 'dokploy-control-plane',
        name: 'Dokploy host',
        host: host,
        status: HealthState.healthy,
        cpu: 0,
        memory: 0,
        disk: 0,
        metricsAvailable: false,
        monitoringConfigured: false,
      );
      final free = await _freeHostMetrics(base);
      if (free.metricsAvailable) return free;
      if (token.isNotEmpty && raw['enabledFeatures'] != false) {
        final url = Uri(
          scheme: 'http',
          host: host,
          port: port,
          path: '/metrics',
        );
        final monitored = await _loadServerMetrics(
          base.copyWith(monitoringConfigured: true),
          url.toString(),
          token,
        );
        if (monitored.metricsAvailable) return monitored;
      }
      return _serverHealthFallback(base);
    } on DokployFailure {
      final health = await _serverHealthFallback(local);
      return health.metricsAvailable ? health : null;
    }
  }

  Future<ServerModel> _serverHealthFallback(
    ServerModel base, {
    String? serverId,
  }) async {
    try {
      final raw = await api
          .serverHealth(serverId: serverId)
          .timeout(const Duration(seconds: 6));
      if (raw is! Map) return base;
      final resources = _mapAt(raw, 'resources');
      final disk = _mapAt(raw, 'disk');
      final memoryTotal = _d(resources['memTotalBytes']);
      final memoryUsed = _d(resources['memUsedBytes']);
      final diskTotal = _d(disk['totalBytes']);
      final diskUsed = _d(disk['usedBytes']);
      if (memoryTotal <= 0 && diskTotal <= 0) return base;
      return base.copyWith(
        memory: memoryTotal <= 0 ? 0 : memoryUsed / memoryTotal * 100,
        disk: diskTotal <= 0 ? 0 : diskUsed / diskTotal * 100,
        memoryUsedGb: memoryUsed / (1024 * 1024 * 1024),
        memoryTotalGb: memoryTotal / (1024 * 1024 * 1024),
        diskTotalGb: diskTotal / (1024 * 1024 * 1024),
        metricsAvailable: true,
      );
    } on Object {
      return base;
    }
  }

  Future<ServerModel> _freeHostMetrics(ServerModel base) async {
    try {
      final raw = await api.applicationMonitoring('dokploy');
      return raw is Map ? _hostFromMonitoring(base, raw) : base;
    } on DokployFailure {
      return base;
    }
  }

  Future<ServerModel> _loadServerMetrics(
    ServerModel base,
    String url,
    String token,
  ) async {
    try {
      final values = _metricList(
        await api
            .serverMetrics(url: url, token: token, dataPoints: 3)
            .timeout(const Duration(seconds: 6)),
      ).whereType<Map>();
      if (values.isEmpty) return base;
      final metric = values.last;
      return base.copyWith(
        cpu: _metricNumber(metric, ['cpu', 'CPU', 'cpuUsage']),
        memory: _metricNumber(metric, [
          'memUsed',
          'memory',
          'memoryUsed',
          'memoryUsedPercentage',
        ]),
        disk: _metricNumber(metric, [
          'diskUsed',
          'diskUsage',
          'diskUsedPercentage',
        ]),
        metricsAvailable: true,
        monitoringConfigured: true,
        uptimeSeconds: _metricNumber(metric, ['uptime']).round(),
        networkInKbps: _metricNumber(metric, ['networkIn']),
        networkOutKbps: _metricNumber(metric, ['networkOut']),
        memoryUsedGb: _metricNumber(metric, ['memUsedGB', 'memoryUsedGB']),
        memoryTotalGb: _metricNumber(metric, ['memTotal', 'memoryTotal']),
        diskTotalGb: _metricNumber(metric, ['totalDisk', 'diskTotal']),
      );
    } on Object {
      return base;
    }
  }

  List<dynamic> _metricList(dynamic data) {
    if (data is List) return data;
    if (data is Map) {
      for (final key in [
        'data',
        'metrics',
        'serverMetrics',
        'items',
        'result',
      ]) {
        final nested = data[key];
        if (nested is List) return nested;
        if (nested is Map) {
          final values = _metricList(nested);
          if (values.isNotEmpty) return values;
        }
      }
      if (data.keys.any(
        (key) => const ['cpu', 'CPU', 'memUsed', 'diskUsed'].contains('$key'),
      )) {
        return [data];
      }
    }
    return const [];
  }

  double _metricNumber(Map metric, List<String> keys) {
    for (final key in keys) {
      if (metric[key] != null) return _d(metric[key]);
    }
    return 0;
  }

  @override
  Future<void> setupMonitoring({String? serverId}) async {
    final random = Random.secure();
    final token = base64UrlEncode(
      List<int>.generate(48, (_) => random.nextInt(256)),
    ).replaceAll('=', '');
    final config = <String, dynamic>{
      'server': {
        'refreshRate': 60,
        'port': 4500,
        'token': token,
        'urlCallback': api.monitoringCallbackUrl,
        'retentionDays': 2,
        'cronJob': '0 0 * * *',
        'thresholds': {'cpu': 0, 'memory': 0},
      },
      'containers': {
        'refreshRate': 60,
        'services': {'include': <String>[], 'exclude': <String>[]},
      },
    };
    if (serverId == null) {
      await api.setupControlPlaneMonitoring(config);
    } else {
      await api.setupServerMonitoring(serverId, config);
    }
  }

  @override
  Future<void> pruneDocker({String? serverId}) =>
      api.cleanDockerPrune(serverId: serverId);

  Map _mapAt(Map parent, String key) {
    final value = parent[key];
    return value is Map ? value : const {};
  }

  bool _isUnavailableCapability(DokployFailure failure) =>
      failure.kind == DokployFailureKind.unauthorized ||
      failure.kind == DokployFailureKind.forbidden ||
      failure.kind == DokployFailureKind.notFound ||
      failure.kind == DokployFailureKind.unsupportedFeature;
  @override
  Future<List<ServiceModel>> services() async {
    final results = await Future.wait<dynamic>([
      _loadBaseServices(),
      deployments(),
    ]);
    final services = results[0] as List<ServiceModel>;
    final recentDeployments = results[1] as List<DeploymentModel>;
    final latest = <String, DeploymentModel>{};
    for (final deployment in recentDeployments) {
      if (deployment.serviceId.isEmpty) continue;
      final current = latest[deployment.serviceId];
      if (current == null || deployment.createdAt.isAfter(current.createdAt)) {
        latest[deployment.serviceId] = deployment;
      }
    }
    return services.map((service) {
      final deployment = latest[service.id];
      return deployment?.status == HealthState.deploying
          ? service.copyWith(status: HealthState.deploying)
          : service;
    }).toList();
  }

  Future<List<ServiceModel>> _loadBaseServices() async {
    try {
      final overview = _list(await api.overviewServices());
      if (overview.isNotEmpty) return _servicesFromOverview(overview);
    } on DokployFailure {
      // overview.services was added in Dokploy 0.30. Fall back to the project
      // hierarchy for older versions and partially upgraded installations.
    }
    // project.all already contains the complete project → environment →
    // service hierarchy in Dokploy v0.29.14. Mapping it directly avoids extra
    // project.one requests and keeps this read path compatible with API keys.
    final services = <ServiceModel>[];
    for (final project in _list(await _projectHierarchy()).whereType<Map>()) {
      final projectName = _s(project, ['name'], 'Unnamed');
      for (final environment in _listAt(project, 'environments')) {
        for (final entry in _serviceKinds.entries) {
          for (final service in _listAt(environment, entry.key)) {
            final kind = entry.value;
            services.add(
              ServiceModel(
                id: _s(service, [_idKey(kind), 'id']),
                name: _s(service, ['name', 'appName'], 'Service'),
                kind: kind,
                status: _serviceState(
                  service[kind == ServiceKind.compose
                      ? 'composeStatus'
                      : 'applicationStatus'],
                ),
                project: projectName,
                image: _s(service, ['dockerImage', 'image']),
                domain: '',
                appName: _s(service, ['appName', 'name']),
                serverId: _s(service, ['serverId']),
                metricsAvailable: false,
              ),
            );
          }
        }
      }
    }
    return services;
  }

  List<ServiceModel> _servicesFromOverview(List<dynamic> raw) =>
      raw.whereType<Map>().map((service) {
        final kind = _kindFromType(_s(service, ['type']));
        return ServiceModel(
          id: _s(service, ['id']),
          name: _s(service, ['name', 'appName'], 'Service'),
          kind: kind,
          status: _serviceState(service['status']),
          project: _s(service, ['projectName'], 'Production'),
          appName: _s(service, ['appName', 'name']),
          serverId: _s(service, ['serverId']),
          metricsAvailable: false,
        );
      }).toList();

  ServiceKind _kindFromType(String value) => switch (value.toLowerCase()) {
        'compose' => ServiceKind.compose,
        'postgres' => ServiceKind.postgres,
        'mysql' => ServiceKind.mysql,
        'mariadb' => ServiceKind.mariadb,
        'mongo' => ServiceKind.mongo,
        'redis' => ServiceKind.redis,
        _ => ServiceKind.application,
      };

  @override
  Future<ServiceModel> serviceDetails(ServiceModel service) async {
    try {
      final raw = switch (service.kind) {
        ServiceKind.application => await api.application(service.id),
        ServiceKind.compose => await api.compose(service.id),
        _ => null,
      };
      if (raw is! Map) return service;

      final domains = _listAt(raw, 'domains');
      var domainLinks = _serviceDomainLinks(domains);
      if (domainLinks.isEmpty) {
        try {
          final response = service.kind == ServiceKind.compose
              ? await api.domainsByCompose(service.id)
              : await api.domainsByApplication(service.id);
          domainLinks = _serviceDomainLinks(_list(response).whereType<Map>());
        } on DokployFailure {
          // A separate domains permission or endpoint may be unavailable.
          // Keep the rest of the service detail usable.
        }
      }
      final reportedStatus = _serviceState(
        raw[service.kind == ServiceKind.compose
            ? 'composeStatus'
            : 'applicationStatus'],
      );
      final detailed = service.copyWith(
        name: _s(raw, ['name'], service.name),
        status: reportedStatus == HealthState.unknown
            ? service.status
            : reportedStatus,
        image: _s(raw, ['dockerImage', 'image'], service.image),
        domain: domains.isEmpty
            ? service.domain
            : _s(domains.first, ['host'], service.domain),
        domainLinks: domainLinks,
        appName: _s(raw, ['appName'], service.appName),
        serverId: _s(raw, ['serverId'], service.serverId),
      );
      if (service.kind != ServiceKind.application ||
          detailed.appName.isEmpty ||
          !(await capabilities()).metrics) {
        return detailed;
      }
      return _applicationWithMonitoring(detailed);
    } on DokployFailure catch (failure) {
      if (_isUnavailableCapability(failure)) return service;
      rethrow;
    }
  }

  List<ServiceDomain> _serviceDomainLinks(Iterable<Map> records) {
    final links = <String, ServiceDomain>{};
    for (final record in records) {
      final https = record['https'];
      final link = ServiceDomain.fromRoute(
        host: _s(record, ['host', 'domain']),
        path: _s(record, ['path']),
        https: https is bool ? https : null,
        hasCustomEntrypoint: _s(record, ['customEntrypoint']).trim().isNotEmpty,
      );
      if (link != null) links[link.url?.toString() ?? link.label] = link;
    }
    return links.values.toList(growable: false);
  }

  @override
  Future<String> composePreview(ServiceModel service) async {
    if (service.kind != ServiceKind.compose) {
      throw ArgumentError.value(
        service.kind,
        'service.kind',
        'Must be Compose',
      );
    }
    final raw = await api.convertedCompose(service.id);
    if (raw is String) return raw;
    if (raw is Map) {
      for (final key in ['composeFile', 'compose', 'yaml', 'content']) {
        final value = raw[key];
        if (value is String) return value;
      }
      return const JsonEncoder.withIndent('  ').convert(raw);
    }
    return '$raw';
  }

  @override
  Future<Map<String, dynamic>> networkSettings(ServiceModel service) async {
    final raw = await api.serviceConfiguration(
      _resourceName(service.kind),
      _idKey(service.kind),
      service.id,
    );
    if (raw is! Map) return const {};
    final settings = <String, dynamic>{};
    for (final entry in raw.entries) {
      final key = '${entry.key}';
      final normalized = key.toLowerCase();
      if (normalized.contains('network') ||
          const {
            'ipam',
            'ipv4address',
            'ipv6address',
            'attachable',
          }.contains(normalized)) {
        settings[key] = entry.value;
      }
    }
    return settings;
  }

  @override
  Future<Map<String, dynamic>> databaseSettings(ServiceModel service) async {
    if (!_isDatabase(service.kind)) return const {};
    final raw = await api.serviceConfiguration(
      _resourceName(service.kind),
      _idKey(service.kind),
      service.id,
    );
    if (raw is! Map) return const {};
    const safeKeys = {
      'name',
      'databaseName',
      'databaseUser',
      'databaseType',
      'dockerImage',
      'image',
      'internalPort',
      'externalPort',
      'appName',
    };
    return {
      for (final entry in raw.entries)
        if (safeKeys.contains('${entry.key}')) '${entry.key}': entry.value,
    };
  }

  bool _isDatabase(ServiceKind kind) => switch (kind) {
        ServiceKind.postgres ||
        ServiceKind.mysql ||
        ServiceKind.mariadb ||
        ServiceKind.mongo ||
        ServiceKind.redis =>
          true,
        _ => false,
      };

  Future<ServiceModel> _applicationWithMonitoring(ServiceModel service) async {
    try {
      return await _agentApplicationMetrics(service);
    } on DokployFailure catch (failure) {
      // Only a genuinely absent endpoint indicates an older Dokploy API.
      // Never use a different endpoint to work around denied permissions.
      if (failure.kind != DokployFailureKind.notFound &&
          failure.kind != DokployFailureKind.unsupportedFeature) {
        if (_isUnavailableCapability(failure)) return service;
        rethrow;
      }
    }
    try {
      final raw = await api.applicationMonitoring(service.appName);
      if (raw is! Map) return service;
      final cpu = _latestMonitoringValue(raw, 'cpu');
      final memory = _latestMonitoringValue(raw, 'memory');
      final network = _latestMonitoringValue(raw, 'network');
      final timestamps = [cpu, memory, network]
          .map((entry) => DateTime.tryParse(_s(entry, ['time'])))
          .whereType<DateTime>()
          .toList();
      final memoryValue = _mapAt(memory, 'value');
      final networkValue = _mapAt(network, 'value');
      final hasMetrics =
          cpu.isNotEmpty || memory.isNotEmpty || network.isNotEmpty;
      return service.copyWith(
        cpu: _d(cpu['value']),
        memoryMb: _toMegabytes(memoryValue['used']),
        networkReceivedMb: _toMegabytes(networkValue['inputMb']),
        networkSentMb: _toMegabytes(networkValue['outputMb']),
        networkMetricsAreRates: false,
        metricsAvailable: hasMetrics,
        metricsUpdatedAt: timestamps.isEmpty
            ? null
            : timestamps.reduce((a, b) => a.isAfter(b) ? a : b),
      );
    } on DokployFailure catch (failure) {
      if (_isUnavailableCapability(failure)) return service;
      rethrow;
    }
  }

  Future<ServiceModel> _agentApplicationMetrics(ServiceModel service) async {
    final raw = await api.agentContainerMetrics(
      serviceId: service.id,
      appName: service.appName,
      serverId: service.serverId.isEmpty ? null : service.serverId,
    );
    final points = raw is Map && raw['enabled'] == true ? raw['points'] : null;
    Map? latest;
    int? latestTime;
    if (points is List) {
      for (final point in points.whereType<Map>()) {
        final timestamp = point['timestamp'];
        if (timestamp is! num ||
            !timestamp.isFinite ||
            timestamp <= 0 ||
            timestamp > 8640000000000000) continue;
        final time = timestamp.toInt();
        if (latestTime == null || time >= latestTime) {
          latest = point;
          latestTime = time;
        }
      }
    }
    if (latest == null || latestTime == null) {
      return service.copyWith(
        metricsAvailable: false,
        networkMetricsAreRates: true,
      );
    }
    double? nonNegative(Object? value) =>
        value is num && value.isFinite && value >= 0 ? value.toDouble() : null;
    final cpu = nonNegative(latest['cpu']);
    final memory = nonNegative(latest['memUsed']);
    final received = nonNegative(latest['netRx']);
    final sent = nonNegative(latest['netTx']);
    const bytesPerMb = 1024 * 1024;
    return service.copyWith(
      // Agent observations are historical; never infer a running service
      // status from them.
      cpu: cpu ?? 0,
      memoryMb: (memory ?? 0) / bytesPerMb,
      networkReceivedMb: (received ?? 0) / bytesPerMb,
      networkSentMb: (sent ?? 0) / bytesPerMb,
      networkMetricsAreRates: true,
      metricsAvailable:
          cpu != null && memory != null && received != null && sent != null,
      metricsUpdatedAt: DateTime.fromMillisecondsSinceEpoch(
        latestTime,
        isUtc: true,
      ),
    );
  }

  Map _latestMonitoringValue(Map raw, String key) {
    final values = raw[key];
    return values is List && values.isNotEmpty && values.last is Map
        ? values.last as Map
        : const {};
  }

  double _toMegabytes(dynamic value) {
    final text = '$value'.trim();
    final amount = _d(text);
    final unit = String.fromCharCodes(
      text.toLowerCase().codeUnits.where(
            (codeUnit) => codeUnit >= 97 && codeUnit <= 122,
          ),
    );
    return switch (unit) {
      'b' => amount / (1024 * 1024),
      'kb' || 'kib' => amount / 1024,
      'gb' || 'gib' => amount * 1024,
      'tb' || 'tib' => amount * 1024 * 1024,
      _ => amount,
    };
  }

  static const _serviceKinds = <String, ServiceKind>{
    'applications': ServiceKind.application,
    'compose': ServiceKind.compose,
    'composes': ServiceKind.compose,
    'postgres': ServiceKind.postgres,
    'mysql': ServiceKind.mysql,
    'mariadb': ServiceKind.mariadb,
    'mongo': ServiceKind.mongo,
    'redis': ServiceKind.redis,
  };

  static const _serviceCollectionKeys = <String>[
    'applications',
    'compose',
    'postgres',
    'mysql',
    'mariadb',
    'mongo',
    'redis',
    'libsql',
  ];

  List<Map> _listAt(Map parent, String key) {
    final value = parent[key];
    return value is List ? value.whereType<Map>().toList() : const [];
  }

  String _idKey(ServiceKind kind) => switch (kind) {
        ServiceKind.application => 'applicationId',
        ServiceKind.compose => 'composeId',
        ServiceKind.postgres => 'postgresId',
        ServiceKind.mysql => 'mysqlId',
        ServiceKind.mariadb => 'mariadbId',
        ServiceKind.mongo => 'mongoId',
        ServiceKind.redis => 'redisId',
      };

  String _resourceName(ServiceKind kind) => switch (kind) {
        ServiceKind.application => 'application',
        ServiceKind.compose => 'compose',
        ServiceKind.postgres => 'postgres',
        ServiceKind.mysql => 'mysql',
        ServiceKind.mariadb => 'mariadb',
        ServiceKind.mongo => 'mongo',
        ServiceKind.redis => 'redis',
      };

  String _deploymentService(Map deployment) {
    for (final key in ['application', 'compose']) {
      final service = deployment[key];
      if (service is Map) {
        final name = _s(service, ['name', 'appName']);
        if (name.isNotEmpty) return name;
      }
    }
    return _s(
        deployment,
        [
          'applicationName',
          'composeName',
          'name',
          'title',
        ],
        'Deployment');
  }

  String _deploymentServiceId(Map deployment) {
    for (final key in ['applicationId', 'composeId']) {
      final value = _s(deployment, [key]);
      if (value.isNotEmpty) return value;
    }
    for (final entry in const {
      'application': 'applicationId',
      'compose': 'composeId',
    }.entries) {
      final service = deployment[entry.key];
      if (service is Map) {
        final value = _s(service, [entry.value, 'id']);
        if (value.isNotEmpty) return value;
      }
    }
    return '';
  }

  @override
  Future<DashboardSnapshot> dashboard() async {
    final caps = await capabilities();
    final results = await Future.wait<dynamic>([
      services(),
      deployments(),
      projects(),
    ]);
    final ss = results[0] as List<ServiceModel>;
    final ds = results[1] as List<DeploymentModel>;
    final ps = results[2] as List<ProjectModel>;
    return DashboardSnapshot(
      running: ss.where((x) => x.status == HealthState.healthy).length,
      stopped: ss.where((x) => x.status == HealthState.stopped).length,
      failed: ss.where((x) => x.status == HealthState.failed).length,
      projects: ps,
      deployments: ds.take(5).toList(),
      // Server inventory and metrics load progressively through their own
      // provider, so a slow monitor cannot block the first dashboard paint.
      servers: const [],
      attention: [
        if (!caps.servers) 'Server inventory is unavailable for this API token',
        if (ss.any((x) => x.status == HealthState.failed))
          '${ss.where((x) => x.status == HealthState.failed).length} service(s) need attention',
      ],
    );
  }

  @override
  Future<List<String>> logs(ServiceModel service, {int tail = 200}) async {
    if (!(await capabilities()).logs) {
      throw _unsupported('${_resourceName(service.kind)}.readLogs');
    }
    final data = service.kind == ServiceKind.application ||
            service.kind == ServiceKind.compose
        ? await api.applicationLogs(service.id, tail: tail)
        : await api.databaseLogs(
            _resourceName(service.kind),
            _idKey(service.kind),
            service.id,
            tail: tail,
          );
    if (data is String) return data.split('\n');
    if (data is List) return data.map((e) => '$e').toList();
    if (data is Map) {
      final v = data['logs'] ?? data['data'];
      if (v is String) return v.split('\n');
      if (v is List) return v.map((e) => '$e').toList();
    }
    return ['$data'];
  }

  @override
  Future<List<ContainerInstance>> containers(ServiceModel service) async {
    if (service.appName.isEmpty) return const [];
    Future<List<ContainerInstance>> load({required bool swarm}) async {
      try {
        final raw = swarm
            ? await api.swarmContainers(
                appName: service.appName,
                stack: service.kind == ServiceKind.compose,
                serverId: service.serverId,
              )
            : await api.containersByAppName(
                appName: service.appName,
                appType: service.kind == ServiceKind.compose
                    ? 'docker-compose'
                    : null,
                serverId: service.serverId,
              );
        return _list(raw)
            .whereType<Map>()
            .map((item) {
              final currentState = _s(item, ['currentState', 'status']);
              return ContainerInstance(
                id: _s(item, ['containerId', 'id']),
                name: _s(item, ['name'], 'Container'),
                state: _s(item, ['state'], 'unknown').toLowerCase(),
                runType: swarm ? 'swarm' : 'native',
                node: _s(item, ['node']),
                status: currentState,
              );
            })
            .where((item) => item.id.isNotEmpty)
            .toList();
      } on DokployFailure {
        return const [];
      }
    }

    final groups = await Future.wait([load(swarm: false), load(swarm: true)]);
    final unique = <String, ContainerInstance>{};
    for (final item in groups.expand((group) => group)) {
      unique['${item.runType}:${item.id}'] = item;
    }
    final result = unique.values.toList()
      ..sort((a, b) {
        if (a.running != b.running) return a.running ? -1 : 1;
        return b.name.compareTo(a.name);
      });
    return result;
  }

  @override
  Stream<List<String>> watchContainerLogs(
    ServiceModel service,
    ContainerInstance container, {
    int tail = 200,
  }) async* {
    final lines = <String>[];
    var remainder = '';
    await for (final chunk in api.containerLogs(
      containerId: container.id,
      runType: container.runType,
      serviceId: service.id,
      serverId: service.serverId,
      tail: tail,
    )) {
      final parts = '$remainder$chunk'.replaceAll('\r', '').split('\n');
      remainder = parts.removeLast();
      lines.addAll(parts.where((line) => line.isNotEmpty));
      if (lines.length > tail) lines.removeRange(0, lines.length - tail);
      yield List.unmodifiable(lines);
    }
    if (remainder.isNotEmpty) {
      lines.add(remainder);
      if (lines.length > tail) lines.removeRange(0, lines.length - tail);
      yield List.unmodifiable(lines);
    }
  }

  @override
  Future<List<String>> deploymentLogs(
    String deploymentId, {
    int tail = 500,
  }) async {
    if (!(await capabilities()).deployments) {
      throw _unsupported('deployment.readLogs');
    }
    final data = await api.deploymentLogs(deploymentId, tail: tail);
    if (data is String) return data.isEmpty ? const [] : data.split('\n');
    if (data is List) return data.map((entry) => '$entry').toList();
    if (data is Map) {
      final logs = data['logs'] ?? data['data'];
      if (logs is String) return logs.isEmpty ? const [] : logs.split('\n');
      if (logs is List) return logs.map((entry) => '$entry').toList();
    }
    return data == null ? const [] : ['$data'];
  }

  @override
  Future<void> start(ServiceModel s) async {
    if (!(await capabilities()).lifecycle) throw _unsupported('start');
    if (s.kind == ServiceKind.compose) return api.startCompose(s.id);
    if (s.kind == ServiceKind.application) return api.startApplication(s.id);
    return api.databaseAction(
      _resourceName(s.kind),
      'start',
      _idKey(s.kind),
      s.id,
    );
  }

  @override
  Future<void> stop(ServiceModel s) async {
    if (!(await capabilities()).lifecycle) throw _unsupported('stop');
    if (s.kind == ServiceKind.compose) return api.stopCompose(s.id);
    if (s.kind == ServiceKind.application) return api.stopApplication(s.id);
    return api.databaseAction(
      _resourceName(s.kind),
      'stop',
      _idKey(s.kind),
      s.id,
    );
  }

  @override
  Future<void> restart(ServiceModel s) async {
    await stop(s);
    await start(s);
  }

  @override
  Future<void> redeploy(ServiceModel s) async {
    if (!(await capabilities()).lifecycle) throw _unsupported('redeploy');
    if (s.kind == ServiceKind.compose) return api.deployCompose(s.id);
    if (s.kind == ServiceKind.application) return api.redeployApplication(s.id);
    return api.databaseAction(
      _resourceName(s.kind),
      'deploy',
      _idKey(s.kind),
      s.id,
    );
  }

  @override
  Future<ServiceEnvironment> environment(ServiceModel service) async {
    final resource = _resourceName(service.kind);
    final raw = await api.serviceConfiguration(
      resource,
      _idKey(service.kind),
      service.id,
    );
    if (raw is! Map) return const ServiceEnvironment();
    return ServiceEnvironment(
      env: _s(raw, ['env']),
      buildArgs: raw['buildArgs'] == null ? null : '${raw['buildArgs']}',
      buildSecrets:
          raw['buildSecrets'] == null ? null : '${raw['buildSecrets']}',
      createEnvFile: raw['createEnvFile'] == true,
    );
  }

  @override
  Future<void> saveEnvironment(
    ServiceModel service,
    ServiceEnvironment environment,
  ) {
    final idKey = _idKey(service.kind);
    final payload = <String, dynamic>{
      idKey: service.id,
      'env': environment.env,
    };
    if (service.kind == ServiceKind.application) {
      payload.addAll({
        'buildArgs': environment.buildArgs,
        'buildSecrets': environment.buildSecrets,
        'createEnvFile': environment.createEnvFile,
      });
    } else if (service.kind == ServiceKind.compose) {
      payload['createEnvFile'] = environment.createEnvFile;
    }
    return api.saveServiceEnvironment(_resourceName(service.kind), payload);
  }

  @override
  Future<DeploymentRollback?> rollbackTarget(
    String applicationId,
    String failedDeploymentId,
  ) async {
    final caps = await capabilities();
    if (applicationId.isEmpty ||
        failedDeploymentId.isEmpty ||
        !caps.deployments ||
        !caps.lifecycle) {
      return null;
    }
    final history = _list(await api.applicationRollbackHistory(applicationId));
    if (history.isEmpty || history.first is! Map) return null;
    if (history.whereType<Map>().any(
          (row) => _deploymentState(row['status']) == HealthState.deploying,
        )) {
      return null;
    }
    final failed = history.first as Map;
    if (_s(failed, ['deploymentId']) != failedDeploymentId ||
        _s(failed, ['applicationId']) != applicationId ||
        !const ['error', 'failed'].contains(failed['status'])) {
      return null;
    }
    final failedAt = DateTime.tryParse(_s(failed, ['createdAt']));
    if (failedAt == null) return null;
    DeploymentRollback? latest;
    for (final row in history.skip(1).whereType<Map>()) {
      if (_s(row, ['applicationId']) != applicationId ||
          row['status'] != 'done' ||
          row['rollback'] is! Map) {
        continue;
      }
      final rollback = row['rollback'] as Map;
      final rawRollbackId = rollback['rollbackId'];
      final rawImage = rollback['image'];
      final targetId = row['deploymentId'];
      if (rawRollbackId is! String ||
          rawImage is! String ||
          targetId is! String) {
        continue;
      }
      final rollbackId = rawRollbackId.trim();
      final image = rawImage.trim();
      final createdAt = DateTime.tryParse(_s(row, ['createdAt']));
      if (targetId.isEmpty ||
          targetId == failedDeploymentId ||
          rollbackId.isEmpty ||
          image.isEmpty ||
          _s(rollback, ['deploymentId']) != targetId ||
          (_s(row, ['rollbackId']).isNotEmpty &&
              _s(row, ['rollbackId']) != rollbackId) ||
          createdAt == null ||
          !createdAt.isBefore(failedAt) ||
          (latest != null && !createdAt.isAfter(latest.createdAt))) {
        continue;
      }
      latest = DeploymentRollback(
        applicationId: applicationId,
        failedDeploymentId: failedDeploymentId,
        targetDeploymentId: targetId,
        rollbackId: rollbackId,
        image: image,
        createdAt: createdAt,
      );
    }
    return latest;
  }

  @override
  Future<void> rollbackDeployment(DeploymentRollback target) async {
    final current = await rollbackTarget(
      target.applicationId,
      target.failedDeploymentId,
    );
    if (current == null || !target.matches(current)) {
      throw const DokployFailure(
        kind: DokployFailureKind.conflict,
        operation: 'rollback.rollback',
        message:
            'Deployment history changed. Review the rollback target again.',
      );
    }
    // Never retry a rollback mutation automatically.
    await api.rollBack(current.rollbackId);
  }

  @override
  Future<void> cancelDeployment(String id) async {
    if (!(await capabilities()).cancelDeployments) {
      throw _unsupported('deployment.killProcess');
    }
    return api.cancelDeployment(id);
  }

  DokployFailure _unsupported(String operation) => DokployFailure(
        kind: DokployFailureKind.unsupportedFeature,
        operation: operation,
        message: 'This API token does not grant access to $operation.',
      );
  @override
  Future<BackupHealth> backupHealth() async {
    final ids = await api.controlPlaneBackupIds();
    if (ids.isEmpty) {
      return const BackupHealth(state: BackupHealthState.noConfiguration);
    }
    // These queries hit backup storage. Check at most eight configured jobs
    // and don't let one failed location hide evidence from the others.
    const maxChecks = 8;
    var incomplete = ids.length > maxChecks;
    BackupArchive? latest;
    final selected = ids.take(maxChecks).toList();
    for (var index = 0; index < selected.length; index += 2) {
      final results = await Future.wait(
        selected.skip(index).take(2).map((id) async {
          try {
            return await api.controlPlaneArchives(id);
          } on DokployFailure {
            return (latest: null, incomplete: true);
          }
        }),
      );
      for (final archives in results) {
        incomplete |= archives.incomplete;
        final archive = archives.latest;
        if (archive != null &&
            (latest == null || archive.modifiedAt.isAfter(latest.modifiedAt))) {
          latest = archive;
        }
      }
    }
    return BackupHealth(
      state: latest != null
          ? BackupHealthState.archiveFound
          : incomplete
              ? BackupHealthState.unavailable
              : BackupHealthState.noArchive,
      latest: latest,
      incomplete: incomplete,
    );
  }

  @override
  Future<List<ScheduleModel>> schedules() async {
    if (!(await capabilities()).schedules) return const [];
    final projects = _list(await _projectHierarchy()).whereType<Map>();
    final targets = <({String id, String type})>[];
    for (final project in projects) {
      for (final environment in _listAt(project, 'environments')) {
        for (final app in _listAt(environment, 'applications')) {
          final id = _s(app, ['applicationId', 'id']);
          if (id.isNotEmpty) targets.add((id: id, type: 'application'));
        }
        for (final compose in _listAt(environment, 'compose')) {
          final id = _s(compose, ['composeId', 'id']);
          if (id.isNotEmpty) targets.add((id: id, type: 'compose'));
        }
      }
    }
    try {
      final servers = _list(await api.servers()).whereType<Map>();
      for (final server in servers) {
        final id = _s(server, ['serverId', 'id']);
        if (id.isNotEmpty) targets.add((id: id, type: 'server'));
      }
    } on DokployFailure {
      // Server schedules are optional for tokens without server access.
    }
    targets.add((id: '', type: 'dokploy-server'));
    final results = await Future.wait(
      targets.map((target) async {
        try {
          return _list(await api.schedules(target.id, target.type));
        } on DokployFailure {
          return const <dynamic>[];
        }
      }),
    );
    final unique = <String, ScheduleModel>{};
    for (final item in results.expand((items) => items).whereType<Map>()) {
      final id = _s(item, ['scheduleId', 'id']);
      if (id.isEmpty) continue;
      final lastRun = DateTime.tryParse(_s(item, ['lastRun', 'lastRunAt']));
      final nextRun = DateTime.tryParse(_s(item, ['nextRun', 'nextRunAt']));
      unique[id] = ScheduleModel(
        id: id,
        name: _s(item, ['name'], 'Scheduled job'),
        cron: _s(item, ['cronExpression', 'schedule']),
        lastStatus: _state(_s(item, ['lastStatus', 'status'])),
        lastRun: lastRun,
        nextRun: nextRun,
      );
    }
    return unique.values.toList();
  }

  @override
  Future<List<DomainModel>> domains() async {
    if (!(await capabilities()).domains) return const [];
    final services = await _loadBaseServices();
    final targets = services.where(
      (service) =>
          service.kind == ServiceKind.application ||
          service.kind == ServiceKind.compose,
    );
    final results = await Future.wait(
      targets.map((service) async {
        try {
          return _list(
            service.kind == ServiceKind.compose
                ? await api.domainsByCompose(service.id)
                : await api.domainsByApplication(service.id),
          );
        } on DokployFailure {
          return const <dynamic>[];
        }
      }),
    );
    final unique = <String, DomainModel>{};
    for (final item in results.expand((items) => items).whereType<Map>()) {
      final id = _s(item, ['domainId', 'id']);
      final host = _s(item, ['host', 'domain']);
      if (id.isEmpty || host.isEmpty) continue;
      unique[id] = DomainModel(
        id: id,
        host: host,
        target: _s(
            item,
            [
              'serviceName',
              'appName',
              'applicationName',
            ],
            'Service'),
        https: item['https'] == true,
        port: _d(item['port']).round(),
      );
    }
    return unique.values.toList();
  }

  @override
  Future<TraefikRequestPage> traefikRequests({int limit = 200}) async {
    final enabledRaw = await api.requestsActive();
    final enabled = enabledRaw == true || '$enabledRaw'.toLowerCase() == 'true';
    if (!enabled) {
      return const TraefikRequestPage(enabled: false, items: [], totalCount: 0);
    }
    final raw = await api.traefikRequests(limit: limit);
    final map = raw is Map ? raw : const {};
    final items = _list(map['data']).whereType<Map>().map((entry) {
      final nanos = _d(entry['Duration']);
      return TraefikRequestModel(
        timestamp: DateTime.tryParse(_s(entry, ['StartUTC', 'time'])) ??
            DateTime.now(),
        method: _s(entry, ['RequestMethod'], 'GET'),
        host: _s(entry, ['RequestHost']),
        path: _s(entry, ['RequestPath'], '/'),
        statusCode: _d(entry['DownstreamStatus']).round(),
        durationMs: nanos / 1000000,
        clientHost: _s(entry, ['ClientHost', 'ClientAddr']),
        router: _s(entry, ['RouterName']),
        service: _s(entry, ['ServiceName']),
        protocol: _s(entry, ['RequestProtocol']),
      );
    }).toList();
    return TraefikRequestPage(
      enabled: true,
      items: items,
      totalCount: _d(map['totalCount']).round().clamp(items.length, 1 << 31),
    );
  }

  @override
  Stream<ServerModel> watchControlPlaneMetrics() async* {
    var base = const ServerModel(
      id: 'dokploy-control-plane',
      name: 'Dokploy host',
      host: 'local',
      status: HealthState.healthy,
      cpu: 0,
      memory: 0,
      disk: 0,
      metricsAvailable: false,
      monitoringConfigured: true,
    );
    try {
      final config = await api.metricsConfig();
      if (config is Map &&
          config.containsKey('enabled') &&
          !config.containsKey('metricsConfig')) {
        // Agent samples are loaded with inventory. Avoid overwriting them
        // with container-only stats from the legacy WebSocket.
        return;
      }
      if (config is Map) {
        final host = _s(config, ['serverIp']);
        if (host.isNotEmpty) {
          base = ServerModel(
            id: base.id,
            name: base.name,
            host: host,
            status: base.status,
            cpu: 0,
            memory: 0,
            disk: 0,
            metricsAvailable: false,
            monitoringConfigured: true,
          );
        }
      }
    } on DokployFailure {
      // The WebSocket can still provide host stats without paid monitoring.
    }
    while (true) {
      try {
        await for (final message in api.dockerStats(appName: 'dokploy')) {
          if (message is Map && message['data'] is Map) {
            final value = _hostFromMonitoring(base, message['data'] as Map);
            if (value.metricsAvailable) yield value;
          }
        }
      } on DokployFailure catch (failure) {
        if (_isUnavailableCapability(failure)) return;
        // Reconnect transient failures after a short backoff.
      } on Object {
        // Reconnect transient failures after a short backoff.
      }
      await Future<void>.delayed(const Duration(seconds: 3));
    }
  }

  @override
  Stream<ServiceModel> watchServiceMetrics(ServiceModel service) async* {
    if (service.appName.isEmpty ||
        (service.kind != ServiceKind.application &&
            service.kind != ServiceKind.compose)) {
      return;
    }
    if (service.kind == ServiceKind.application) {
      // v0.32 samples are collected once per minute via the control plane.
      // Use REST rather than requiring WebSocket permissions for monitoring.
      while (true) {
        try {
          yield await _agentApplicationMetrics(service);
        } on DokployFailure catch (failure) {
          if (failure.kind == DokployFailureKind.notFound ||
              failure.kind == DokployFailureKind.unsupportedFeature) {
            break; // Older Dokploy: use the existing live stats transport.
          }
          if (_isUnavailableCapability(failure)) return;
          // Transient failures retry at the same bounded cadence.
        }
        await Future<void>.delayed(const Duration(seconds: 60));
      }
    }
    final appType =
        service.kind == ServiceKind.compose ? 'docker-compose' : 'application';
    while (true) {
      try {
        await for (final message in api.dockerStats(
          appName: service.appName,
          appType: appType,
          serviceId: service.id,
        )) {
          if (message is Map && message['data'] is Map) {
            yield _serviceFromMonitoring(service, message['data'] as Map);
          }
        }
      } on DokployFailure catch (failure) {
        if (_isUnavailableCapability(failure)) return;
        // Reconnect transient failures after a short backoff.
      } on Object {
        // Reconnect transient failures after a short backoff.
      }
      await Future<void>.delayed(const Duration(seconds: 3));
    }
  }

  ServerModel _hostFromMonitoring(ServerModel base, Map raw) {
    final cpu = _monitoringEntry(raw, 'cpu');
    final memory = _monitoringEntry(raw, 'memory');
    final disk = _monitoringEntry(raw, 'disk');
    final network = _monitoringEntry(raw, 'network');
    final memoryValue = _mapAt(memory, 'value');
    final diskValue = _mapAt(disk, 'value');
    final networkValue = _mapAt(network, 'value');
    final usedMb = _toMegabytes(memoryValue['used']);
    final totalMb = _toMegabytes(memoryValue['total']);
    final diskTotal = _d(diskValue['diskTotal']);
    final hasMetrics = cpu.isNotEmpty || memory.isNotEmpty || disk.isNotEmpty;
    return base.copyWith(
      cpu: _d(cpu['value']),
      memory: totalMb <= 0 ? 0 : usedMb / totalMb * 100,
      disk: _d(diskValue['diskUsedPercentage']),
      metricsAvailable: hasMetrics,
      monitoringConfigured: true,
      memoryUsedGb: usedMb / 1024,
      memoryTotalGb: totalMb / 1024,
      diskTotalGb: diskTotal,
      networkInKbps: _d(networkValue['inputMb']),
      networkOutKbps: _d(networkValue['outputMb']),
    );
  }

  ServiceModel _serviceFromMonitoring(ServiceModel service, Map raw) {
    final cpu = _monitoringEntry(raw, 'cpu');
    final memory = _monitoringEntry(raw, 'memory');
    final network = _monitoringEntry(raw, 'network');
    final memoryValue = _mapAt(memory, 'value');
    final networkValue = _mapAt(network, 'value');
    final timestamps = [cpu, memory, network]
        .map((entry) => DateTime.tryParse(_s(entry, ['time'])))
        .whereType<DateTime>()
        .toList();
    return service.copyWith(
      // Docker only emits this stream while the container is running. A fresh
      // sample is therefore stronger runtime evidence than the persisted
      // application/compose operation status.
      status: HealthState.healthy,
      cpu: _d(cpu['value']),
      memoryMb: _toMegabytes(memoryValue['used']),
      networkReceivedMb: _d(networkValue['inputMb']),
      networkSentMb: _d(networkValue['outputMb']),
      metricsAvailable:
          cpu.isNotEmpty || memory.isNotEmpty || network.isNotEmpty,
      metricsUpdatedAt: timestamps.isEmpty
          ? DateTime.now()
          : timestamps.reduce((a, b) => a.isAfter(b) ? a : b),
    );
  }

  Map _monitoringEntry(Map raw, String key) {
    final value = raw[key];
    if (value is Map) return value;
    if (value is List && value.isNotEmpty && value.last is Map) {
      return value.last as Map;
    }
    return const {};
  }
}

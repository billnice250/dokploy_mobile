import 'package:dokploy_mobile/data/dokploy_api.dart';
import 'package:dokploy_mobile/data/real_repository.dart';
import 'package:dokploy_mobile/domain/failures.dart';
import 'package:dokploy_mobile/domain/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('maps Dokploy permission flags into capabilities', () async {
    final repository = RealDokployRepository(
      _FakeApi(
        permissionPayload: const {
          'service': {'read': true},
          'deployment': {'read': true, 'create': true, 'cancel': false},
          'logs': {'read': true},
          'server': {'read': false},
          'monitoring': {'read': false},
        },
      ),
    );

    final capabilities = await repository.capabilities();

    expect(capabilities.deployments, isTrue);
    expect(capabilities.lifecycle, isTrue);
    expect(capabilities.cancelDeployments, isFalse);
    expect(capabilities.logs, isTrue);
    expect(capabilities.servers, isFalse);
  });

  test('does not call optional endpoints denied by permissions', () async {
    final api = _FakeApi();
    final repository = RealDokployRepository(api);

    expect(await repository.deployments(), isEmpty);
    expect(await repository.servers(), isEmpty);
    expect(api.deploymentCalls, 0);
    expect(api.serverCalls, 0);
  });

  test('maps the nested project.all hierarchy without project.one', () async {
    final api = _FakeApi(projectPayload: _projectFixture);
    final repository = RealDokployRepository(api);

    final projects = await repository.projects();
    final services = await repository.services();

    expect(projects.single.name, 'Home media server');
    expect(projects.single.environmentCount, 1);
    expect(projects.single.serviceCount, 3);
    expect(
      services.map((service) => service.name),
      containsAll(['fixaar', 'plex', 'jellyfin']),
    );
    expect(api.projectOneCalls, 0);
  });

  test('server permission denial does not break the dashboard', () async {
    final repository = RealDokployRepository(
      _FakeApi(
        serverFailure: _unauthorized('server.all'),
        permissionPayload: const {
          'server': {'read': true},
        },
      ),
    );

    final dashboard = await repository.dashboard();

    expect(dashboard.servers, isEmpty);
    expect(dashboard.projects, isEmpty);
  });

  test('core project authentication denial is not swallowed', () async {
    final repository = RealDokployRepository(
      _FakeApi(projectFailure: _unauthorized('project.all')),
    );

    await expectLater(
      repository.projects(),
      throwsA(
        isA<DokployFailure>().having(
          (failure) => failure.kind,
          'kind',
          DokployFailureKind.unauthorized,
        ),
      ),
    );
  });

  test('maps deployment detail metadata and bounded logs', () async {
    final repository = RealDokployRepository(
      _FakeApi(
        permissionPayload: const {
          'deployment': {'read': true},
        },
        deploymentPayload: const [
          {
            'deploymentId': 'deployment-1',
            'title': 'Manual deployment',
            'status': 'done',
            'createdAt': '2026-08-14T10:00:00.000Z',
            'startedAt': '2026-08-14T10:00:01.000Z',
            'finishedAt': '2026-08-14T10:00:06.000Z',
            'errorMessage': null,
            'composeId': 'compose-1',
            'compose': {'composeId': 'compose-1', 'name': 'jellyfin'},
          },
        ],
        deploymentLogPayload: 'building\ndeploying\ndone',
      ),
    );

    final deployment = (await repository.deployments()).single;
    final logs = await repository.deploymentLogs(deployment.id, tail: 3);

    expect(deployment.service, 'jellyfin');
    expect(deployment.serviceId, 'compose-1');
    expect(deployment.title, 'Manual deployment');
    expect(deployment.durationSeconds, 5);
    expect(logs, ['building', 'deploying', 'done']);
  });

  test('maps a running deployment as deploying, not healthy', () async {
    final repository = RealDokployRepository(
      _FakeApi(
        permissionPayload: const {
          'deployment': {'read': true},
        },
        deploymentPayload: const [
          {
            'deploymentId': 'active-deployment',
            'status': 'running',
            'createdAt': '2026-08-16T10:00:00.000Z',
            'startedAt': '2026-08-16T10:00:01.000Z',
            'applicationId': 'application-1',
          },
        ],
      ),
    );

    final deployment = (await repository.deployments()).single;

    expect(deployment.status, HealthState.deploying);
    expect(deployment.finishedAt, isNull);
  });

  test(
    'preserves application build settings when saving environment',
    () async {
      final api = _FakeApi(
        applicationPayload: const {
          'env': 'TOKEN=old',
          'buildArgs': 'FLAVOR=production',
          'buildSecrets': 'NPM_TOKEN=secret',
          'createEnvFile': true,
        },
      );
      final repository = RealDokployRepository(api);
      const service = ServiceModel(
        id: 'application-1',
        name: 'app',
        kind: ServiceKind.application,
        status: HealthState.healthy,
      );

      final environment = await repository.environment(service);
      await repository.saveEnvironment(
        service,
        environment.copyWith(env: 'TOKEN=new'),
      );

      expect(api.savedEnvironmentResource, 'application');
      expect(api.savedEnvironmentPayload, {
        'applicationId': 'application-1',
        'env': 'TOKEN=new',
        'buildArgs': 'FLAVOR=production',
        'buildSecrets': 'NPM_TOKEN=secret',
        'createEnvFile': true,
      });
    },
  );

  test('restart waits for stop before starting the service', () async {
    final api = _FakeApi(
      permissionPayload: const {
        'deployment': {'create': true},
      },
    );
    final repository = RealDokployRepository(api);
    const service = ServiceModel(
      id: 'application-1',
      name: 'app',
      kind: ServiceKind.application,
      status: HealthState.healthy,
    );

    await repository.restart(service);

    expect(api.lifecycleCalls, ['stop', 'start']);
  });

  test('enriches server inventory with the latest monitoring sample', () async {
    final repository = RealDokployRepository(
      _FakeApi(
        permissionPayload: const {
          'server': {'read': true},
          'monitoring': {'read': true},
        },
        serverPayload: const [
          {
            'serverId': 'server-1',
            'name': 'Production',
            'ipAddress': '10.0.0.8',
            'serverStatus': 'active',
            'metricsConfig': {
              'server': {'port': 4500, 'token': 'metrics-secret'},
            },
          },
        ],
        serverMetricPayload: const [
          {
            'cpu': '17.5',
            'memUsed': '62.3',
            'memUsedGB': '5.0',
            'memTotal': '8.0',
            'diskUsed': '48.2',
            'totalDisk': '120.0',
            'networkIn': '12.1',
            'networkOut': '4.7',
            'uptime': 86400,
          },
        ],
      ),
    );

    final server = (await repository.servers()).single;

    expect(server.status, HealthState.healthy);
    expect(server.metricsAvailable, isTrue);
    expect(server.cpu, 17.5);
    expect(server.memory, 62.3);
    expect(server.disk, 48.2);
    expect(server.diskTotalGb, 120);
    expect(server.diskFreeGb, closeTo(62.16, 0.01));
    expect(server.uptimeSeconds, 86400);
  });

  test('maps wrapped metrics and formatted percentage values', () async {
    final repository = RealDokployRepository(
      _FakeApi(
        permissionPayload: const {
          'server': {'read': true},
          'monitoring': {'read': true},
        },
        serverPayload: const [
          {
            'serverId': 'server-1',
            'name': 'Production',
            'ipAddress': '10.0.0.8',
            'serverStatus': 'active',
            'metricsConfig': {
              'server': {'port': 4500, 'token': 'metrics-secret'},
            },
          },
        ],
        serverMetricPayload: const {
          'data': {
            'metrics': [
              {
                'CPU': '21.4%',
                'memoryUsedPercentage': '63,5 %',
                'diskUsedPercentage': '71.25%',
                'diskTotal': '240 GB',
              },
            ],
          },
        },
      ),
    );

    final server = (await repository.servers()).single;

    expect(server.metricsAvailable, isTrue);
    expect(server.monitoringConfigured, isTrue);
    expect(server.cpu, 21.4);
    expect(server.memory, 63.5);
    expect(server.disk, 71.25);
    expect(server.diskTotalGb, 240);
  });

  test(
    'configures monitoring with a generated token and targets cleanup',
    () async {
      final api = _FakeApi();
      final repository = RealDokployRepository(api);

      await repository.setupMonitoring();
      await repository.pruneDocker(serverId: 'server-1');

      final serverConfig = api.controlPlaneMonitoringConfig?['server'] as Map;
      expect(serverConfig['token'], isA<String>());
      expect(
        (serverConfig['token'] as String).length,
        greaterThanOrEqualTo(64),
      );
      expect(serverConfig['port'], 4500);
      expect(
        serverConfig['urlCallback'],
        'https://dokploy.example.com/api/trpc/notification.receiveNotification',
      );
      expect(api.prunedServerId, 'server-1');
    },
  );

  test(
    'lists distinct application URLs without using container ports',
    () async {
      final api = _DomainApi(
        applicationData: const {
          'domains': [
            {
              'host': 'app.example.com',
              'https': true,
              'path': '/api',
              'port': 8080,
            },
            {'host': 'app.example.com', 'https': true, 'path': '/api'},
            {'host': 'old.example.com', 'https': false, 'path': '/'},
            {
              'host': 'private.example.com',
              'https': true,
              'customEntrypoint': 'internal',
            },
            {'host': 'metadata.example.com', 'path': '/preview'},
            {'host': 'https://other.example.com', 'https': true},
            {'host': 'user:password@other.example.com', 'https': true},
            {'host': 'app.example.com', 'path': '/hello\nworld', 'https': true},
            {
              'host': 'app.example.com',
              'path': '/hi?token=sample',
              'https': true,
            },
            {'host': 'app.example.com', 'path': '/hi\u202e', 'https': true},
          ],
        },
      );
      final result = await RealDokployRepository(api).serviceDetails(
        const ServiceModel(
          id: 'app-1',
          name: 'App',
          kind: ServiceKind.application,
          status: HealthState.healthy,
        ),
      );
      expect(api.requestedCompose, isNull);
      expect(result.domainLinks.map((domain) => domain.label), [
        'app.example.com/api',
        'old.example.com',
        'private.example.com',
        'metadata.example.com/preview',
      ]);
      expect(result.domainLinks.map((domain) => domain.url?.toString()), [
        'https://app.example.com/api',
        'http://old.example.com',
        null,
        null,
      ]);
    },
  );

  test(
    'reads Compose domains by ID when omitted from service detail',
    () async {
      final api = _DomainApi();
      final result = await RealDokployRepository(api).serviceDetails(
        const ServiceModel(
          id: 'compose-1',
          name: 'Before',
          kind: ServiceKind.compose,
          status: HealthState.healthy,
        ),
      );
      expect(api.requestedCompose, 'compose-1');
      expect(result.name, 'Stack');
      expect(
        result.domainLinks.single.url.toString(),
        'https://stack.example.com/ui',
      );
    },
  );

  test('a denied domain lookup does not hide Compose detail', () async {
    final result = await RealDokployRepository(_DomainApi(denyCompose: true))
        .serviceDetails(
      const ServiceModel(
        id: 'compose-1',
        name: 'Before',
        kind: ServiceKind.compose,
        status: HealthState.healthy,
      ),
    );
    expect(result.name, 'Stack');
    expect(result.domainLinks, isEmpty);
  });

  test(
    'hydrates application metadata and preserves monitoring units',
    () async {
      final api = _FakeApi(
        permissionPayload: const {
          'monitoring': {'read': true},
        },
        applicationPayload: const {
          'applicationId': 'application-1',
          'name': 'ollama',
          'appName': 'internal-applications-ollama-mx5teo',
          'dockerImage': 'ollama/ollama:latest',
          'domains': [
            {'host': 'ollama.example.com'},
          ],
        },
        applicationMonitoringPayload: const {
          'cpu': [
            {'value': '401.55%', 'time': '2026-08-16T08:00:00.000Z'},
          ],
          'memory': [
            {
              'value': {'used': '7.368GiB', 'total': '12.1GiB'},
              'time': '2026-08-16T08:00:00.000Z',
            },
          ],
          'network': [
            {
              'value': {'inputMb': '10.4MB', 'outputMb': '3.73MB'},
              'time': '2026-08-16T08:00:00.000Z',
            },
          ],
        },
      );
      final repository = RealDokployRepository(api);
      const listed = ServiceModel(
        id: 'application-1',
        name: 'ollama',
        kind: ServiceKind.application,
        status: HealthState.healthy,
        metricsAvailable: false,
      );

      final service = await repository.serviceDetails(listed);

      expect(service.appName, 'internal-applications-ollama-mx5teo');
      expect(service.image, 'ollama/ollama:latest');
      expect(service.domain, 'ollama.example.com');
      expect(service.metricsAvailable, isTrue);
      expect(service.cpu, 401.55);
      expect(service.memoryMb, closeTo(7544.832, 0.001));
      expect(service.networkReceivedMb, 10.4);
      expect(service.networkSentMb, 3.73);
      expect(
        service.metricsUpdatedAt,
        DateTime.parse('2026-08-16T08:00:00.000Z'),
      );
    },
  );
  test(
    'v0.32 agent service metrics are scoped, mapped, and not treated as runtime health',
    () async {
      final api = _FakeApi(
        permissionPayload: const {
          'monitoring': {'read': true},
        },
        applicationPayload: const {
          'name': 'worker',
          'appName': 'project-worker-abc',
          'serverId': 'server-a',
          'applicationStatus': 'idle',
        },
        agentContainerPayload: const {
          'enabled': true,
          'points': [
            {
              'timestamp': 1790000000000,
              'cpu': 2,
              'memUsed': 1048576,
              'netRx': 0,
              'netTx': 0,
            },
            {
              'timestamp': 1790000006000,
              'cpu': 175.5,
              'memUsed': 2097152,
              'netRx': 1048576,
              'netTx': 524288,
            },
            {
              'timestamp': 1790000003000,
              'cpu': 3,
              'memUsed': 0,
              'netRx': 0,
              'netTx': 0,
            },
          ],
        },
      );
      final repository = RealDokployRepository(api);
      const listed = ServiceModel(
        id: 'app-a',
        name: 'worker',
        kind: ServiceKind.application,
        status: HealthState.stopped,
        metricsAvailable: false,
      );
      final detail = await repository.serviceDetails(listed);
      expect(api.agentRequest, ['app-a', 'project-worker-abc', 'server-a']);
      expect(api.legacyMonitoringCalls, 0);
      expect(detail.metricsAvailable, isTrue);
      expect(detail.networkMetricsAreRates, isTrue);
      expect(detail.cpu, 175.5);
      expect(detail.memoryMb, 2);
      expect(detail.networkReceivedMb, 1);
      expect(detail.networkSentMb, .5);
      expect(
        detail.metricsUpdatedAt,
        DateTime.fromMillisecondsSinceEpoch(1790000006000, isUtc: true),
      );
      expect(detail.status, HealthState.stopped);
    },
  );

  test(
    'v0.32 monitoring denial does not fall back to another procedure',
    () async {
      final api = _FakeApi(
        permissionPayload: const {
          'monitoring': {'read': true},
        },
        applicationPayload: const {'appName': 'worker'},
        agentFailure: const DokployFailure(
          kind: DokployFailureKind.forbidden,
          operation: 'agent metrics',
          message: 'Forbidden',
        ),
      );
      final result = await RealDokployRepository(api).serviceDetails(
        const ServiceModel(
          id: 'app-a',
          name: 'worker',
          kind: ServiceKind.application,
          status: HealthState.unknown,
          metricsAvailable: false,
        ),
      );
      expect(result.metricsAvailable, isFalse);
      expect(api.legacyMonitoringCalls, 0);
    },
  );
}

DokployFailure _unauthorized(String operation) => DokployFailure(
      kind: DokployFailureKind.unauthorized,
      operation: operation,
      message: 'Unauthorized',
      statusCode: 401,
    );

class _DomainApi extends _FakeApi {
  _DomainApi({
    Map<String, dynamic> applicationData = const {},
    this.denyCompose = false,
  }) : super(applicationPayload: applicationData);

  final bool denyCompose;
  String? requestedCompose;

  @override
  Future<dynamic> compose(String id) async => {'name': 'Stack'};

  @override
  Future<dynamic> domainsByCompose(String id) async {
    requestedCompose = id;
    if (denyCompose) throw _unauthorized('domain.byComposeId');
    return {
      'data': [
        {'host': 'stack.example.com', 'path': '/ui', 'https': true},
      ],
    };
  }
}

class _FakeApi extends DokployApi {
  _FakeApi({
    this.serverFailure,
    this.projectFailure,
    this.projectPayload = const <dynamic>[],
    this.permissionPayload = const <String, dynamic>{},
    this.deploymentPayload = const <dynamic>[],
    this.deploymentLogPayload = '',
    this.serverPayload = const <dynamic>[],
    this.serverMetricPayload = const <dynamic>[],
    this.applicationPayload = const <String, dynamic>{},
    this.applicationMonitoringPayload = const <String, dynamic>{},
    this.agentContainerPayload,
    this.agentFailure,
  }) : super(baseUrl: 'https://dokploy.example.com', apiKey: 'test-token');

  final DokployFailure? serverFailure;
  final DokployFailure? projectFailure;
  final dynamic projectPayload;
  final dynamic permissionPayload;
  final dynamic deploymentPayload;
  final dynamic deploymentLogPayload;
  final dynamic serverPayload;
  final dynamic serverMetricPayload;
  final dynamic applicationPayload;
  final dynamic applicationMonitoringPayload;
  final dynamic agentContainerPayload;
  final DokployFailure? agentFailure;
  List<String?>? agentRequest;
  int legacyMonitoringCalls = 0;
  int projectOneCalls = 0;
  int deploymentCalls = 0;
  int serverCalls = 0;
  Map<String, dynamic>? controlPlaneMonitoringConfig;
  String? savedEnvironmentResource;
  Map<String, dynamic>? savedEnvironmentPayload;
  final List<String> lifecycleCalls = [];
  String? prunedServerId;

  @override
  Future<dynamic> projects() async {
    if (projectFailure case final failure?) throw failure;
    return projectPayload;
  }

  @override
  Future<dynamic> permissions() async => permissionPayload;

  @override
  Future<dynamic> project(String id) async {
    projectOneCalls++;
    throw StateError('project.one should not be needed for project.all data');
  }

  @override
  Future<dynamic> application(String id) async => applicationPayload;

  @override
  Future<dynamic> serviceConfiguration(
    String resource,
    String idKey,
    String id,
  ) async =>
      applicationPayload;

  @override
  Future<void> saveServiceEnvironment(
    String resource,
    Map<String, dynamic> payload,
  ) async {
    savedEnvironmentResource = resource;
    savedEnvironmentPayload = payload;
  }

  @override
  Future<void> stopApplication(String id) async {
    lifecycleCalls.add('stop');
  }

  @override
  Future<void> startApplication(String id) async {
    lifecycleCalls.add('start');
  }

  @override
  Future<dynamic> agentContainerMetrics({
    required String serviceId,
    required String appName,
    String? serverId,
  }) async {
    agentRequest = [serviceId, appName, serverId];
    if (agentFailure case final failure?) throw failure;
    if (agentContainerPayload == null) {
      throw const DokployFailure(
        kind: DokployFailureKind.notFound,
        operation: 'agent metrics',
        message: 'Not found',
      );
    }
    return agentContainerPayload;
  }

  @override
  Future<dynamic> applicationMonitoring(String appName) async {
    legacyMonitoringCalls++;
    return applicationMonitoringPayload;
  }

  @override
  Future<dynamic> deploymentsCentralized() async {
    deploymentCalls++;
    return deploymentPayload;
  }

  @override
  Future<dynamic> deploymentLogs(String id, {int tail = 500}) async =>
      deploymentLogPayload;

  @override
  Future<dynamic> servers() async {
    serverCalls++;
    if (serverFailure case final failure?) throw failure;
    return serverPayload;
  }

  @override
  Future<dynamic> metricsConfig() async => const <String, dynamic>{};

  @override
  Future<dynamic> serverMetrics({
    required String url,
    required String token,
    int dataPoints = 1,
  }) async =>
      serverMetricPayload;

  @override
  Future<void> setupControlPlaneMonitoring(
    Map<String, dynamic> metricsConfig,
  ) async {
    controlPlaneMonitoringConfig = metricsConfig;
  }

  @override
  Future<void> cleanDockerPrune({String? serverId}) async {
    prunedServerId = serverId;
  }
}

const _projectFixture = <dynamic>[
  {
    'projectId': 'project-1',
    'name': 'Home media server',
    'description': '',
    'environments': [
      {
        'environmentId': 'environment-1',
        'name': 'production',
        'applications': [
          {
            'applicationId': 'application-1',
            'name': 'fixaar',
            'applicationStatus': 'done',
          },
        ],
        'compose': [
          {'composeId': 'compose-1', 'name': 'plex', 'composeStatus': 'done'},
          {
            'composeId': 'compose-2',
            'name': 'jellyfin',
            'composeStatus': 'done',
          },
        ],
        'postgres': <dynamic>[],
        'mysql': <dynamic>[],
        'mariadb': <dynamic>[],
        'mongo': <dynamic>[],
        'redis': <dynamic>[],
      },
    ],
  },
];

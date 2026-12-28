import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../domain/failures.dart';
import '../domain/models.dart';
import '../domain/terminal_session.dart';
import 'tls_credentials.dart';

/// Thin RPC-style Dokploy transport. Endpoint names and transport failures stay
/// here so they cannot leak into widgets or app-owned domain models.
class DokployApi {
  DokployApi({
    required String baseUrl,
    required String apiKey,
    SecurityContext? securityContext,
    bool sendApiKey = true,
    HttpClientAdapter? adapter,
  })  : monitoringCallbackUrl = _monitoringCallbackUrl(baseUrl),
        _baseUri = Uri.parse(baseUrl.trim()),
        _apiKey = apiKey.trim(),
        _sendApiKey = sendApiKey,
        _securityContext = securityContext,
        _dio = Dio(
          BaseOptions(
            baseUrl: _apiBaseUrl(baseUrl),
            connectTimeout: const Duration(seconds: 10),
            sendTimeout: const Duration(seconds: 15),
            receiveTimeout: const Duration(seconds: 30),
            headers: {
              if (sendApiKey && apiKey.trim().isNotEmpty)
                'x-api-key': apiKey.trim(),
              'Accept': 'application/json',
              'Content-Type': 'application/json',
            },
          ),
        ) {
    if (adapter != null) {
      _dio.httpClientAdapter = adapter;
    } else if (securityContext != null) {
      _dio.httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () => HttpClient(context: securityContext),
      );
    }
    if (kDebugMode) {
      _dio.interceptors.add(_SafeHttpLogger(apiKey.trim()));
    }
  }

  factory DokployApi.forInstance({
    required DokployInstance instance,
    required InstanceSecrets secrets,
    HttpClientAdapter? adapter,
  }) {
    final usesClientCertificate = instance.authMode != InstanceAuthMode.apiKey;
    final needsSecurityContext = instance.hasCustomCa || usesClientCertificate;
    return DokployApi(
      baseUrl: instance.baseUrl,
      apiKey: secrets.apiKey,
      sendApiKey: instance.authMode != InstanceAuthMode.clientCertificate,
      securityContext:
          needsSecurityContext ? buildSecurityContext(instance, secrets) : null,
      adapter: adapter,
    );
  }

  final Dio _dio;
  final Uri _baseUri;
  final String _apiKey;
  final bool _sendApiKey;
  final SecurityContext? _securityContext;

  /// Public callback consumed by Dokploy's monitoring sidecar for threshold
  /// events. This must be an absolute URL even when thresholds are disabled.
  final String monitoringCallbackUrl;

  Future<dynamic> get(
    String procedure, [
    Map<String, dynamic>? query,
    CancelToken? cancelToken,
  ]) async {
    try {
      return (await _dio.get<dynamic>(
        procedure,
        queryParameters: query,
        cancelToken: cancelToken,
      ))
          .data;
    } on DioException catch (error) {
      throw mapDioFailure(error, procedure);
    }
  }

  Future<dynamic> post(
    String procedure, [
    Map<String, dynamic>? body,
    CancelToken? cancelToken,
  ]) async {
    try {
      // Mutations are deliberately never retried here.
      return (await _dio.post<dynamic>(
        procedure,
        data: body ?? const {},
        cancelToken: cancelToken,
      ))
          .data;
    } on DioException catch (error) {
      throw mapDioFailure(error, procedure);
    }
  }

  // Notification webhook credentials are sensitive, so never follow redirects
  // nor include the request/response body in debug logs.
  Future<dynamic> notificationRequest(String procedure,
      Map<String, dynamic> body) async {
    if (_baseUri.scheme != 'https') {
      throw const DokployFailure(
        kind: DokployFailureKind.unsupportedFeature,
        operation: 'Notification setup',
        message: 'HTTPS is required to send webhook credentials.',
      );
    }
    try {
      return (await _dio.post<dynamic>(procedure,
          data: body, options: Options(followRedirects: false))).data;
    } catch (_) {
      throw const DokployFailure(
        kind: DokployFailureKind.unsupportedFeature,
        operation: 'Notification setup',
        message: 'Webhook configuration unavailable. Use manual setup.',
      );
    }
  }

  Future<dynamic> installedDokployVersion() =>
      _updateRequest('settings.getDokployVersion', 'GET');

  Future<dynamic> dokployUpdateStatus() =>
      _updateRequest('settings.getUpdateData', 'POST');

  Future<dynamic> requestDokployUpgrade() {
    if (_baseUri.scheme != 'https') {
      throw const DokployFailure(
        kind: DokployFailureKind.unsupportedFeature,
        operation: 'Dokploy upgrade',
        message: 'An HTTPS connection is required to upgrade Dokploy.',
      );
    }
    return _updateRequest('settings.updateServer', 'POST');
  }

  Future<dynamic> _updateRequest(String procedure, String method) async {
    try {
      return (await _dio.request<dynamic>(
        procedure,
        data: method == 'POST' ? const <String, dynamic>{} : null,
        options: Options(method: method, followRedirects: false),
      ))
          .data;
    } on DioException catch (error) {
      throw mapDioFailure(error, procedure);
    }
  }

  Future<dynamic> serverDiagnostics({String? serverId}) => get(
        'docker.getServerHealth',
        {if (serverId != null) 'serverId': serverId, 'sinceHours': 24},
      );

  Future<dynamic> serverContainers({String? serverId}) =>
      get('docker.getContainers', {if (serverId != null) 'serverId': serverId});

  Future<void> containerAction(
    String id,
    ContainerAction action, {
    String? serverId,
  }) async {
    if (!RegExp(r'^[a-zA-Z0-9._-]+$').hasMatch(id)) {
      throw ArgumentError('Invalid container ID');
    }
    await post('docker.${action.name}Container', {
      'containerId': id,
      if (serverId != null) 'serverId': serverId,
    });
  }

  Future<TerminalSession> openTerminal({
    String? serverId,
    String? containerId,
    String? serviceId,
    String username = 'root',
    int port = 22,
  }) async {
    if (containerId != null &&
        (!RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9._-]*$').hasMatch(containerId) ||
            containerId.length > 128)) {
      throw ArgumentError('Invalid container ID');
    }
    if (port < 1 || port > 65535 || username.trim().isEmpty) {
      throw ArgumentError('Invalid SSH connection settings');
    }
    final uri = _baseUri.replace(
      scheme: _baseUri.scheme == 'https' ? 'wss' : 'ws',
      path: containerId == null ? '/terminal' : '/docker-container-terminal',
      queryParameters: {
        if (containerId == null) ...{
          'serverId': serverId ?? 'local',
          'username': username,
          'port': '$port',
        } else ...{
          'containerId': containerId,
          if (serviceId != null && serviceId.isNotEmpty) 'serviceId': serviceId,
          'activeWay': 'sh',
          if (serverId != null) 'serverId': serverId,
        },
        'cols': '80',
        'rows': '24',
      },
      fragment: null,
    );
    // Await the native handshake before constructing a stream channel. A
    // failed channel's sink can otherwise remain pending without a listener.
    final client = HttpClient(context: _securityContext)
      ..connectionTimeout = const Duration(seconds: 10);
    try {
      final socket = await WebSocket.connect(
        uri.toString(),
        headers: _authenticationHeaders,
        customClient: client,
      ).timeout(const Duration(seconds: 10));
      socket.pingInterval = const Duration(seconds: 20);
      return _SocketTerminalSession(IOWebSocketChannel(socket), client);
    } catch (error) {
      client.close(force: true);
      throw _webSocketFailure(error, 'terminal');
    }
  }

  Future<String> activeOrganizationName() async {
    final result = await get('organization.active');
    final name = result is Map ? result['name'] : null;
    if (name is! String || name.trim().isEmpty) {
      throw const FormatException('Could not verify the active organization.');
    }
    return name.trim();
  }

  Future<dynamic> projects() => get('project.all');
  Future<dynamic> overviewServices() => get('overview.services');

  // Dokploy's inventory response can include account and destination details.
  // Keep only control-plane backup IDs, never the rest of the response.
  Future<Set<String>> controlPlaneBackupIds() async {
    final raw = await _backupHealthRead('user.getBackups');
    if (raw is! Map || raw['backups'] is! List) {
      throw _backupResponseUnavailable;
    }
    return {
      for (final item in raw['backups'] as List)
        if (item is Map && item['databaseType'] == 'web-server')
          _checkedBackupId(item['backupId']),
    };
  }

  Future<({BackupArchive? latest, bool incomplete})> controlPlaneArchives(
    String backupId,
  ) async {
    final id = _checkedBackupId(backupId);
    final raw = await _backupHealthRead(
      'trpc/backup.listBackupFilesByBackupId',
      {
        'input': jsonEncode({
          'json': {'backupId': id},
        }),
      },
    );
    final result = raw is Map ? raw['result'] : null;
    final data = result is Map ? result['data'] : null;
    final files = data is Map ? data['json'] : null;
    if (files is! List) throw _backupResponseUnavailable;

    BackupArchive? latest;
    var incomplete = false;
    for (final file in files) {
      if (file is! Map || file['Name'] is! String || file['IsDir'] is! bool) {
        incomplete = true;
        continue;
      }
      final name = file['Name'] as String;
      if (file['IsDir'] == true ||
          _controlPlaneArchiveName.firstMatch(name)?.end != name.length) {
        continue;
      }
      final size = file['Size'];
      final rawTime = file['ModTime'];
      final modifiedAt = rawTime is String &&
              rawTime.length <= 40 &&
              _backupTimestamp.firstMatch(rawTime)?.end == rawTime.length
          ? DateTime.tryParse(rawTime)
          : null;
      if (size is! int ||
          size <= 0 ||
          modifiedAt == null ||
          modifiedAt.year < 2000 ||
          modifiedAt.isAfter(DateTime.now().add(const Duration(minutes: 5)))) {
        incomplete = true;
        continue;
      }
      if (latest == null || modifiedAt.isAfter(latest.modifiedAt)) {
        latest = BackupArchive(
          modifiedAt: modifiedAt.toUtc(),
          sizeBytes: size,
          encrypted: name.endsWith('.zip.bin'),
        );
      }
    }
    return (latest: latest, incomplete: incomplete);
  }

  static final _controlPlaneArchiveName = RegExp(
    r'^webserver-backup-[^/\r\n]+\.zip(?:\.bin)?$',
  );
  static final _backupTimestamp = RegExp(
    r'^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:Z|[+-][0-9]{2}:[0-9]{2})$',
  );
  static final _backupId = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

  static String _checkedBackupId(Object? id) {
    if (id is! String || _backupId.firstMatch(id)?.end != id.length) {
      throw _backupResponseUnavailable;
    }
    return id;
  }

  static const _backupResponseUnavailable = DokployFailure(
    kind: DokployFailureKind.unsupportedFeature,
    operation: 'backup health',
    message: 'Dokploy did not return verifiable backup information.',
  );

  Future<dynamic> _backupHealthRead(
    String procedure, [
    Map<String, dynamic>? query,
  ]) async {
    if (_baseUri.scheme != 'https') {
      throw const DokployFailure(
        kind: DokployFailureKind.tlsFailure,
        operation: 'backup health',
        message: 'Connect over HTTPS to check backup health.',
      );
    }
    try {
      return (await _dio.get<dynamic>(
        procedure,
        queryParameters: query,
        options: Options(followRedirects: false),
      ))
          .data;
    } on DioException catch (error) {
      final failure = mapDioFailure(error, procedure);
      // Do not surface raw Dokploy errors; they can contain storage details.
      throw DokployFailure(
        kind: failure.kind,
        operation: 'backup health',
        message: 'Dokploy could not check backup storage.',
      );
    }
  }

  Future<dynamic> backupFiles({
    required String destinationId,
    String search = '',
    String? serverId,
  }) =>
      get('backup.listBackupFiles', {
        'destinationId': destinationId,
        'search': search,
        if (serverId != null && serverId.isNotEmpty) 'serverId': serverId,
      });
  Future<dynamic> permissions() => get('user.getPermissions');
  Future<dynamic> homeStats() => get('project.homeStats');
  Future<dynamic> project(String id) => get('project.one', {'projectId': id});

  Future<dynamic> application(String id) =>
      get('application.one', {'applicationId': id});

  /// v0.32 agent metrics. Scope the read to the exact application and host.
  Future<dynamic> agentContainerMetrics({
    required String serviceId,
    required String appName,
    String? serverId,
  }) =>
      get('server.getAgentContainerMetrics', {
        'serviceId': serviceId,
        'appName': appName,
        'range': '1h',
        if (serverId != null && serverId.isNotEmpty) 'serverId': serverId,
      });

  Future<dynamic> applicationMonitoring(String appName) =>
      get('application.readAppMonitoring', {'appName': appName});
  Future<dynamic> applicationLogs(String id, {int tail = 200}) => get(
        'application.readLogs',
        {'applicationId': id, 'tail': tail.clamp(1, 10000)},
      );
  Future<void> startApplication(String id) async =>
      post('application.start', {'applicationId': id});
  Future<void> stopApplication(String id) async =>
      post('application.stop', {'applicationId': id});
  Future<void> redeployApplication(String id) async =>
      post('application.redeploy', {'applicationId': id});

  Future<dynamic> serviceConfiguration(
    String resource,
    String idKey,
    String id,
  ) =>
      get('$resource.one', {idKey: id});

  Future<void> saveServiceEnvironment(
    String resource,
    Map<String, dynamic> payload,
  ) async =>
      post('$resource.saveEnvironment', payload);

  Future<dynamic> compose(String id) => get('compose.one', {'composeId': id});
  Future<dynamic> convertedCompose(String id) =>
      get('compose.getConvertedCompose', {'composeId': id});
  Future<dynamic> composeServices(String id) =>
      get('compose.loadServices', {'composeId': id});
  Future<void> deployCompose(String id) async =>
      post('compose.deploy', {'composeId': id});
  Future<void> stopCompose(String id) async =>
      post('compose.stop', {'composeId': id});
  Future<void> startCompose(String id) async =>
      post('compose.start', {'composeId': id});

  Future<dynamic> deploymentsByApplication(String id) =>
      get('deployment.all', {'applicationId': id});
  Future<dynamic> applicationRollbackHistory(String applicationId) =>
      get('deployment.allByType', {'type': 'application', 'id': applicationId});

  Future<void> rollBack(String rollbackId) async =>
      post('rollback.rollback', {'rollbackId': rollbackId});

  Future<dynamic> deploymentsByCompose(String id) =>
      get('deployment.allByCompose', {'composeId': id});
  Future<dynamic> deploymentsCentralized() => get('deployment.allCentralized');
  Future<dynamic> deploymentQueue() => get('deployment.queueList');
  Future<dynamic> deploymentLogs(String id, {int tail = 500}) => get(
        'deployment.readLogs',
        {'deploymentId': id, 'tail': tail.clamp(1, 10000)},
      );
  Future<void> cancelDeployment(String id) async =>
      post('deployment.killProcess', {'deploymentId': id});

  Future<dynamic> schedules(String id, String scheduleType) =>
      get('schedule.list', {'id': id, 'scheduleType': scheduleType});

  Future<dynamic> domainsByApplication(String id) =>
      get('domain.byApplicationId', {'applicationId': id});
  Future<dynamic> domainsByCompose(String id) =>
      get('domain.byComposeId', {'composeId': id});

  Future<dynamic> servers() => get('server.all');
  Future<dynamic> serverHealth({String? serverId}) => get(
        'docker.getServerHealth',
        {if (serverId != null && serverId.isNotEmpty) 'serverId': serverId},
      );
  Future<dynamic> serverSecurity(String serverId) =>
      get('server.security', {'serverId': serverId});
  bool _usesAgent = false;

  Future<dynamic> metricsConfig() async {
    try {
      final status = await get('user.getMonitoringStatus');
      _usesAgent = true;
      return status;
    } on DokployFailure catch (error) {
      if (error.kind != DokployFailureKind.notFound) rethrow;
      _usesAgent = false;
      return get('user.getMetricsToken');
    }
  }

  Future<dynamic> agentMetrics({String? serverId}) async {
    final result = await get('server.getAgentMetrics', {
      'range': '1h',
      if (serverId != null) 'serverId': serverId,
    });
    if (result is Map && result['points'] is List) _usesAgent = true;
    return result;
  }

  Future<dynamic> serverMetrics({
    required String url,
    required String token,
    int dataPoints = 1,
  }) =>
      get('server.getServerMetrics', {
        'url': url,
        'token': token,
        'dataPoints': '$dataPoints',
      });
  Future<void> setupControlPlaneMonitoring(
    Map<String, dynamic> metricsConfig,
  ) async =>
      post('admin.setupMonitoring', {
        if (!_usesAgent) 'metricsConfig': metricsConfig,
      });
  Future<void> setupServerMonitoring(
    String serverId,
    Map<String, dynamic> metricsConfig,
  ) async =>
      post('server.setupMonitoring', {
        'serverId': serverId,
        if (!_usesAgent) 'metricsConfig': metricsConfig,
      });
  Future<void> cleanDockerPrune({String? serverId}) async => post(
        'settings.cleanDockerPrune',
        {if (serverId != null) 'serverId': serverId},
      );

  Future<dynamic> requestsActive() => get('settings.haveActivateRequests');

  Future<dynamic> containersByAppName({
    required String appName,
    String? appType,
    String? serverId,
  }) =>
      get('docker.getContainersByAppNameMatch', {
        'appName': appName,
        if (appType != null) 'appType': appType,
        if (serverId != null && serverId.isNotEmpty) 'serverId': serverId,
      });

  Future<dynamic> swarmContainers({
    required String appName,
    required bool stack,
    String? serverId,
  }) =>
      get(
        stack
            ? 'docker.getStackContainersByAppName'
            : 'docker.getServiceContainersByAppName',
        {
          'appName': appName,
          if (serverId != null && serverId.isNotEmpty) 'serverId': serverId,
        },
      );

  /// readStatsLogs is intentionally omitted from Dokploy's generated OpenAPI
  /// document. It remains a protected tRPC query used by Dokploy's own
  /// Requests screen, so use the standard tRPC envelope here.
  Future<dynamic> traefikRequests({int limit = 200}) async {
    final input = {
      'page': {'pageIndex': 0, 'pageSize': limit.clamp(1, 500)},
      'sort': {'id': 'time', 'desc': true},
    };
    final raw = await get('trpc/settings.readStatsLogs', {
      'input': jsonEncode({'json': input}),
    });
    if (raw is Map) {
      final result = raw['result'];
      if (result is Map) {
        final data = result['data'];
        if (data is Map && data.containsKey('json')) return data['json'];
      }
    }
    return raw;
  }

  Stream<dynamic> dockerStats({
    required String appName,
    String appType = 'application',
    String? serviceId,
  }) async* {
    final scheme = _baseUri.scheme == 'https' ? 'wss' : 'ws';
    final uri = _baseUri.replace(
      scheme: scheme,
      path: '/listen-docker-stats-monitoring',
      queryParameters: {
        'appName': appName,
        'appType': appType,
        if (serviceId != null && serviceId.isNotEmpty) 'serviceId': serviceId,
      },
      fragment: null,
    );
    final client = _webSocketClient();
    final channel = IOWebSocketChannel.connect(
      uri,
      headers: _authenticationHeaders,
      customClient: client,
      pingInterval: const Duration(seconds: 20),
      connectTimeout: const Duration(seconds: 10),
    );
    try {
      await channel.ready;
      await for (final message in channel.stream) {
        if (message is String) yield jsonDecode(message);
      }
      if (channel.closeCode == WebSocketStatus.policyViolation) {
        throw const DokployFailure(
          kind: DokployFailureKind.forbidden,
          operation: 'listen-docker-stats-monitoring',
          message: 'WebSocket access denied.',
        );
      }
    } catch (error) {
      if (error is DokployFailure) rethrow;
      throw _webSocketFailure(error, 'listen-docker-stats-monitoring');
    } finally {
      await _closeWebSocket(channel, client);
    }
  }

  Stream<String> containerLogs({
    required String containerId,
    required String runType,
    required String serviceId,
    String? serverId,
    int tail = 200,
  }) async* {
    final scheme = _baseUri.scheme == 'https' ? 'wss' : 'ws';
    final uri = _baseUri.replace(
      scheme: scheme,
      path: '/docker-container-logs',
      queryParameters: {
        'containerId': containerId,
        'tail': '${tail.clamp(1, 10000)}',
        'since': 'all',
        'runType': runType,
        'serviceId': serviceId,
        if (serverId != null && serverId.isNotEmpty) 'serverId': serverId,
      },
      fragment: null,
    );
    final client = _webSocketClient();
    final channel = IOWebSocketChannel.connect(
      uri,
      headers: _authenticationHeaders,
      customClient: client,
      pingInterval: const Duration(seconds: 20),
      connectTimeout: const Duration(seconds: 10),
    );
    try {
      await channel.ready;
      await for (final message in channel.stream) {
        if (message is String) yield message;
      }
      if (channel.closeCode == WebSocketStatus.policyViolation) {
        throw const DokployFailure(
          kind: DokployFailureKind.forbidden,
          operation: 'docker-container-logs',
          message: 'WebSocket access denied.',
        );
      }
    } catch (error) {
      if (error is DokployFailure) rethrow;
      throw _webSocketFailure(error, 'docker-container-logs');
    } finally {
      await _closeWebSocket(channel, client);
    }
  }

  Future<dynamic> postgres(String id) =>
      get('postgres.one', {'postgresId': id});
  Future<dynamic> postgresLogs(String id) =>
      get('postgres.readLogs', {'postgresId': id});
  Future<void> startPostgres(String id) async =>
      post('postgres.start', {'postgresId': id});
  Future<void> stopPostgres(String id) async =>
      post('postgres.stop', {'postgresId': id});
  Future<void> deployPostgres(String id) async =>
      post('postgres.deploy', {'postgresId': id});

  Future<dynamic> databaseLogs(
    String resource,
    String idKey,
    String id, {
    int tail = 200,
  }) =>
      get('$resource.readLogs', {idKey: id, 'tail': tail.clamp(1, 10000)});

  Future<void> databaseAction(
    String resource,
    String action,
    String idKey,
    String id,
  ) async =>
      post('$resource.$action', {idKey: id});

  Map<String, String> get _authenticationHeaders => {
        if (_sendApiKey && _apiKey.isNotEmpty) 'x-api-key': _apiKey,
      };

  // The IO channel wraps native handshake errors. Never expose the raw
  // request URI or server exception, which can include private details.
  DokployFailure _webSocketFailure(Object error, String operation) {
    final cause = error is WebSocketChannelException ? error.inner : error;
    final status = cause is WebSocketException ? cause.httpStatusCode : null;
    final denied = status == 401 || status == 403;
    return DokployFailure(
      kind: status == 401
          ? DokployFailureKind.unauthorized
          : status == 403
              ? DokployFailureKind.forbidden
              : DokployFailureKind.connectionFailed,
      operation: operation,
      statusCode: status,
      message: denied
          ? 'WebSocket access denied. Check account permissions and API key access.'
          : 'WebSocket connection failed. Check server availability and permissions.',
    );
  }

  Future<void> _closeWebSocket(
    IOWebSocketChannel channel,
    HttpClient? client,
  ) async {
    try {
      await channel.sink.close().timeout(const Duration(seconds: 2));
    } catch (_) {
      // Preserve the original failure.
    } finally {
      client?.close(force: true);
    }
  }

  HttpClient? _webSocketClient() =>
      _securityContext == null ? null : HttpClient(context: _securityContext);
}

String _apiBaseUrl(String input) {
  final uri = Uri.parse(input.trim());
  var path = uri.path;
  while (path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  if (!path.endsWith('/api')) path = '$path/api';
  return uri.replace(path: '$path/').toString();
}

String _monitoringCallbackUrl(String input) {
  final uri = Uri.parse(input.trim());
  return uri
      .replace(
        path: '/api/trpc/notification.receiveNotification',
        query: null,
        fragment: null,
      )
      .toString();
}

class _SafeHttpLogger extends Interceptor {
  _SafeHttpLogger(this.apiKey) {
    _write('configured x-api-key: ${_credentialDescription(apiKey)}');
  }

  final String apiKey;

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    options.extra['_dokployLogStartedAt'] =
        DateTime.now().microsecondsSinceEpoch;
    _write('→ ${options.method} ${_safeUri(options.uri)}');
    _write('  headers: ${_sanitize(options.headers)}');
    if (options.data != null &&
        !(options.uri.pathSegments.lastOrNull ?? '').startsWith('notification.')) {
      _write('  body: ${_format(options.data)}');
    }
    handler.next(options);
  }

  @override
  void onResponse(
    Response<dynamic> response,
    ResponseInterceptorHandler handler,
  ) {
    _write(
      '← ${response.statusCode} ${response.requestOptions.method} '
      '${_safeUri(response.requestOptions.uri)} '
      '(${_elapsed(response.requestOptions)})',
    );
    if (!_omitResponseDetails(response.requestOptions)) {
      _write('  response: ${_format(response.data)}');
    }
    handler.next(response);
  }

  @override
  void onError(DioException error, ErrorInterceptorHandler handler) {
    final response = error.response;
    _write(
      '← ERROR ${response?.statusCode ?? error.type.name} '
      '${error.requestOptions.method} ${_safeUri(error.requestOptions.uri)} '
      '(${_elapsed(error.requestOptions)})',
    );
    if (!_omitResponseDetails(error.requestOptions)) {
      if (response?.data != null) {
        _write('  response: ${_format(response?.data)}');
      }
      _write('  message: ${error.message}');
    }
    handler.next(error);
  }

  // These endpoints can expose private addresses, images, and settings.
  bool _omitResponseDetails(RequestOptions options) {
    final procedure = options.uri.pathSegments.lastOrNull ?? '';
    return procedure.startsWith('notification.') ||
        procedure.startsWith('domain.') ||
        const {
          'server.getAgentContainerMetrics',
          'settings.getDokployVersion',
          'settings.getUpdateData',
          'settings.updateServer',
        }.contains(procedure) ||
        procedure.startsWith('backup.') ||
        procedure == 'user.getBackups' ||
        procedure.startsWith('rollback.') ||
        (procedure == 'deployment.allByType' &&
            options.queryParameters['type'] == 'application');
  }

  String _elapsed(RequestOptions options) {
    final started = options.extra['_dokployLogStartedAt'];
    if (started is! int) return 'unknown duration';
    final elapsed = DateTime.now().microsecondsSinceEpoch - started;
    return '${(elapsed / 1000).round()} ms';
  }

  String _format(dynamic value) {
    final rendered = '${_sanitize(value)}';
    const limit = 4000;
    return rendered.length <= limit
        ? rendered
        : '${rendered.substring(0, limit)}… <truncated>';
  }

  dynamic _sanitize(dynamic value, {String? key}) {
    if (key != null && _isSensitiveKey(key)) {
      if (key.toLowerCase() == 'x-api-key' && value is String) {
        return _credentialDescription(value);
      }
      return '<redacted>';
    }
    if (value is Map) {
      return value.map(
        (entryKey, entryValue) =>
            MapEntry('$entryKey', _sanitize(entryValue, key: '$entryKey')),
      );
    }
    if (value is Iterable) return value.map(_sanitize).toList();
    return value;
  }

  bool _isSensitiveKey(String key) {
    final normalized = String.fromCharCodes(
      key.toLowerCase().codeUnits.where(
            (codeUnit) => codeUnit >= 97 && codeUnit <= 122,
          ),
    );
    return normalized.contains('password') ||
        normalized.contains('secret') ||
        normalized.contains('token') ||
        normalized.contains('apikey') ||
        normalized.contains('authorization') ||
        normalized.contains('cookie') ||
        normalized == 'env' ||
        normalized == 'domains' ||
        normalized == 'fullcontext';
  }

  Uri _safeUri(Uri uri) {
    if (uri.queryParameters.isEmpty) return uri;
    if ((uri.pathSegments.lastOrNull ?? '').startsWith('backup.') ||
        uri.pathSegments.lastOrNull == 'server.getAgentContainerMetrics') {
      return uri.replace(queryParameters: {'query': '<redacted>'});
    }
    return uri.replace(
      queryParameters: uri.queryParameters.map(
        (key, value) =>
            MapEntry(key, _isSensitiveKey(key) ? '<redacted>' : value),
      ),
    );
  }

  String _credentialDescription(String value) {
    final normalized = value.trim();
    final fingerprint = sha256.convert(utf8.encode(normalized)).toString();
    final whitespace =
        normalized.length == value.length ? '' : ', whitespace-trimmed';
    return '<redacted length=${normalized.length}, '
        'sha256=${fingerprint.substring(0, 12)}$whitespace>';
  }

  void _write(String message) => debugPrint('[Dokploy HTTP] $message');
}

DokployFailure mapDioFailure(DioException error, String operation) {
  final status = error.response?.statusCode;
  final serverMessage = _serverMessage(error.response?.data);
  final kind = status != null && status >= 500
      ? DokployFailureKind.server
      : switch (status) {
          400 || 422 => DokployFailureKind.validation,
          401 => DokployFailureKind.unauthorized,
          403 => DokployFailureKind.forbidden,
          404 => DokployFailureKind.notFound,
          409 => DokployFailureKind.conflict,
          _ => switch (error.type) {
              DioExceptionType.connectionTimeout ||
              DioExceptionType.sendTimeout ||
              DioExceptionType.receiveTimeout =>
                DokployFailureKind.timeout,
              DioExceptionType.badCertificate => DokployFailureKind.tlsFailure,
              DioExceptionType.connectionError =>
                DokployFailureKind.connectionFailed,
              _ => DokployFailureKind.unknown,
            },
        };
  final fallback = switch (kind) {
    DokployFailureKind.unauthorized => 'The API key was rejected.',
    DokployFailureKind.forbidden =>
      'The API key lacks permission for this operation.',
    DokployFailureKind.notFound =>
      'The requested Dokploy resource was not found.',
    DokployFailureKind.connectionFailed =>
      'Could not connect to the Dokploy instance.',
    DokployFailureKind.tlsFailure =>
      'The server certificate could not be verified.',
    DokployFailureKind.timeout => 'The Dokploy request timed out.',
    DokployFailureKind.conflict => 'Dokploy reported a conflicting operation.',
    DokployFailureKind.validation => 'Dokploy rejected the request data.',
    DokployFailureKind.server => 'Dokploy reported a server error.',
    _ => 'The Dokploy request failed.',
  };
  return DokployFailure(
    kind: kind,
    operation: operation,
    message: serverMessage ?? fallback,
    statusCode: status,
  );
}

String? _serverMessage(dynamic data) {
  if (data is Map && data['message'] is String) {
    final message = (data['message'] as String).trim();
    return message.isEmpty ? null : message;
  }
  return null;
}

class _SocketTerminalSession implements TerminalSession {
  _SocketTerminalSession(this.channel, this.client);
  final IOWebSocketChannel channel;
  final HttpClient? client;
  @override
  Stream<String> get output => channel.stream.map(
        (event) => event is String
            ? event
            : utf8.decode(event as List<int>, allowMalformed: true),
      );
  @override
  void write(String data) => channel.sink.add(data);
  @override
  void resize(int columns, int rows) => channel.sink.add(
        jsonEncode({
          'type': 'resize',
          'cols': columns.clamp(1, 1000),
          'rows': rows.clamp(1, 1000),
        }),
      );
  @override
  Future<void> close() async {
    try {
      await channel.sink.close().timeout(const Duration(seconds: 2));
    } catch (_) {
      // A broken peer may never finish the closing handshake.
    } finally {
      client?.close(force: true);
    }
  }
}

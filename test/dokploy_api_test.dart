import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dokploy_mobile/data/dokploy_api.dart';
import 'package:dokploy_mobile/data/tls_credentials.dart';
import 'package:dokploy_mobile/domain/failures.dart';
import 'package:dokploy_mobile/domain/models.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('uses the /api path and sends x-api-key', () async {
    final adapter = _RecordingAdapter();
    final api = DokployApi(
      baseUrl: 'https://dokploy.example.com/',
      apiKey: '  test-token  ',
      adapter: adapter,
    );

    await api.projects();

    expect(
      adapter.request?.uri.toString(),
      'https://dokploy.example.com/api/project.all',
    );
    expect(adapter.request?.headers['x-api-key'], 'test-token');
  });

  test('does not duplicate an /api suffix in the instance URL', () async {
    final adapter = _RecordingAdapter();
    final api = DokployApi(
      baseUrl: 'https://dokploy.example.com/api/',
      apiKey: 'test-token',
      adapter: adapter,
    );

    await api.projects();

    expect(
      adapter.request?.uri.toString(),
      'https://dokploy.example.com/api/project.all',
    );
  });

  test('client-certificate-only mode does not send an API key', () async {
    final adapter = _RecordingAdapter();
    final api = DokployApi.forInstance(
      instance: const DokployInstance(
        id: 'mtls',
        name: 'mTLS proxy',
        baseUrl: 'https://dokploy.example.com',
        authMode: InstanceAuthMode.clientCertificate,
      ),
      secrets: const InstanceSecrets(apiKey: 'must-not-be-sent'),
      adapter: adapter,
    );

    await api.projects();

    expect(adapter.request?.headers, isNot(contains('x-api-key')));
  });

  test('uses the protected tRPC envelope for Traefik request logs', () async {
    final adapter = _RecordingAdapter(
      response: '{"result":{"data":{"json":{"data":[],"totalCount":7}}}}',
    );
    final api = DokployApi(
      baseUrl: 'https://dokploy.example.com',
      apiKey: 'test-token',
      adapter: adapter,
    );

    final result = await api.traefikRequests(limit: 50) as Map;

    expect(
      adapter.request?.uri.path,
      '/api/trpc/settings.readStatsLogs',
    );
    expect(result['totalCount'], 7);
    final input = adapter.request?.uri.queryParameters['input'];
    expect(input, contains('"pageSize":50'));
  });

  test('debug logs omit standalone and embedded domain payloads', () async {
    final logs = <String>[];
    final previous = debugPrint;
    debugPrint = (message, {wrapWidth}) {
      if (message != null) logs.add(message);
    };
    addTearDown(() => debugPrint = previous);
    final adapter = _RecordingAdapter(
      response: '[{"host":"internal-only.example","path":"/private-route"}]',
    );
    final api = DokployApi(
        baseUrl: 'https://dokploy.example.com',
        apiKey: 'test-token',
        adapter: adapter);
    await api.domainsByApplication('app-1');
    adapter.response = '{"domains":[{"host":"second-internal.example"}]}';
    await api.application('app-1');
    final log = logs.join('\n');
    expect(log, contains('domain.byApplicationId'));
    expect(log, isNot(contains('internal-only.example')));
    expect(log, isNot(contains('/private-route')));
    expect(log, isNot(contains('second-internal.example')));
  });

  group('Dokploy transport failure mapping', () {
    test('maps unauthorized responses without exposing request headers', () {
      final request = RequestOptions(
        path: '/project.all',
        headers: const {'x-api-key': 'must-not-leak'},
      );
      final failure = mapDioFailure(
        DioException(
          requestOptions: request,
          response: Response<dynamic>(
            requestOptions: request,
            statusCode: 401,
            data: const {'message': 'Invalid API token'},
          ),
          type: DioExceptionType.badResponse,
        ),
        'project.all',
      );

      expect(failure.kind, DokployFailureKind.unauthorized);
      expect(failure.operation, 'project.all');
      expect(failure.message, 'Invalid API token');
      expect(failure.toString(), isNot(contains('must-not-leak')));
    });

    test('distinguishes TLS and timeout failures', () {
      final request = RequestOptions(path: '/project.all');

      expect(
        mapDioFailure(
          DioException(
            requestOptions: request,
            type: DioExceptionType.badCertificate,
          ),
          'project.all',
        ).kind,
        DokployFailureKind.tlsFailure,
      );
      expect(
        mapDioFailure(
          DioException(
            requestOptions: request,
            type: DioExceptionType.connectionTimeout,
          ),
          'project.all',
        ).kind,
        DokployFailureKind.timeout,
      );
    });
  });
}

class _RecordingAdapter implements HttpClientAdapter {
  _RecordingAdapter({this.response = '[]'});

  String response;
  RequestOptions? request;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    request = options;
    return ResponseBody.fromString(response, 200, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    });
  }

  @override
  void close({bool force = false}) {}
}

import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dokploy_mobile/core/biometric_confirmation.dart';
import 'package:dokploy_mobile/core/providers.dart';
import 'package:dokploy_mobile/data/dokploy_api.dart';
import 'package:dokploy_mobile/data/mock_repository.dart';
import 'package:dokploy_mobile/data/real_repository.dart';
import 'package:dokploy_mobile/domain/failures.dart';
import 'package:dokploy_mobile/domain/models.dart';
import 'package:dokploy_mobile/screens/deployment_detail.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('uses the nearest previous saved rollback for the same app', () async {
    final adapter = _RollbackAdapter();
    final repository = _real(adapter);
    final target = await repository.rollbackTarget('app-1', 'failed');
    expect(target?.image, 'app:v7');
    expect(target?.targetDeploymentId, 'older');
    expect(adapter.lookups, 1);
    expect(adapter.writes, isEmpty);

    await repository.rollbackDeployment(target!);
    expect(adapter.lookups, 2);
    expect(adapter.writes, [
      {'rollbackId': 'rb-7'}
    ]);
  });

  test('new deployments and concurrent work block stale recovery', () async {
    final adapter = _RollbackAdapter();
    final repository = _real(adapter);
    final target = (await repository.rollbackTarget('app-1', 'failed'))!;
    adapter.history = [
      ..._history,
      _row('concurrent', 'running', 4),
    ];
    await expectLater(
        repository.rollbackDeployment(target),
        throwsA(isA<DokployFailure>().having(
          (failure) => failure.kind,
          'kind',
          DokployFailureKind.conflict,
        )));
    adapter.history = [_row('newest', 'done', 6), ..._history];
    expect(await repository.rollbackTarget('app-1', 'failed'), isNull);
    expect(adapter.writes, isEmpty);
  });

  test('refuses mismatched snapshots and tokens without create access',
      () async {
    final denied = _RollbackAdapter()..canCreate = false;
    expect(await _real(denied).rollbackTarget('app-1', 'failed'), isNull);
    expect(denied.lookups, 0);

    final adapter = _RollbackAdapter()
      ..history = [
        _history.first,
        {
          ..._row('older', 'done', 3),
          'rollback': {
            'rollbackId': 'rb-7',
            'deploymentId': 'different',
            'image': 'app:v7'
          },
        }
      ];
    expect(await _real(adapter).rollbackTarget('app-1', 'failed'), isNull);
    expect(adapter.writes, isEmpty);
  });

  testWidgets('a confirmed rollback requires biometrics and cannot double-send',
      (tester) async {
    final repo = _WidgetRepository();
    final auth = _Auth();
    await tester.pumpWidget(ProviderScope(
      overrides: [
        repositoryProvider.overrideWith((ref) => repo),
        currentInstanceProvider.overrideWith((ref) => const DokployInstance(
              id: 'real',
              name: 'Production',
              baseUrl: 'https://dokploy.example.test',
            )),
        sensitiveOperationAuthorizerProvider.overrideWithValue(auth),
      ],
      child: const MaterialApp(
          home: DeploymentDetailScreen(deploymentId: 'failed')),
    ));
    await tester.pumpAndSettle();
    final open = find.text('Roll back to previous deployment');
    await tester.tap(open);
    await tester.pumpAndSettle();
    expect(find.textContaining('does not roll back database data'),
        findsOneWidget);
    expect(repo.writes, 0);
    await tester.tap(find.text('Confirm rollback'));
    await tester.pumpAndSettle();
    expect(auth.calls, 1);
    expect(repo.writes, 0);

    auth.allow = true;
    await tester.tap(open);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Confirm rollback'));
    await tester.pumpAndSettle();
    expect(repo.writes, 1);
    expect(open, findsNothing);
    expect(find.text('Rollback sent'), findsOneWidget);
  });
}

RealDokployRepository _real(_RollbackAdapter adapter) =>
    RealDokployRepository(DokployApi(
      baseUrl: 'https://dokploy.example.test',
      apiKey: 'fixture-token',
      adapter: adapter,
    ));

Map<String, dynamic> _row(String id, String status, int day,
        {String applicationId = 'app-1', String? rollbackId, String? image}) =>
    {
      'deploymentId': id,
      'applicationId': applicationId,
      'status': status,
      'createdAt': DateTime.utc(2026, 12, day).toIso8601String(),
      if (rollbackId != null) 'rollbackId': rollbackId,
      if (rollbackId != null)
        'rollback': {
          'rollbackId': rollbackId,
          'deploymentId': id,
          'image': image,
        },
    };

final _history = [
  _row('failed', 'error', 5),
  _row('other-app', 'done', 4,
      applicationId: 'app-2', rollbackId: 'other-rb', image: 'other:v9'),
  _row('older', 'done', 3, rollbackId: 'rb-7', image: 'app:v7'),
  _row('oldest', 'done', 2, rollbackId: 'rb-6', image: 'app:v6'),
];

class _RollbackAdapter implements HttpClientAdapter {
  bool canCreate = true;
  List<Map<String, dynamic>> history = _history;
  int lookups = 0;
  final writes = <Object?>[];

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? data,
      Future<void>? cancelFuture) async {
    final procedure = options.uri.pathSegments.last;
    Object payload;
    switch (procedure) {
      case 'user.getPermissions':
        payload = {
          'deployment': {'read': true, 'create': canCreate}
        };
      case 'deployment.allByType':
        expect(options.method, 'GET');
        expect(options.queryParameters, {'type': 'application', 'id': 'app-1'});
        lookups++;
        payload = history;
      case 'rollback.rollback':
        expect(options.method, 'POST');
        writes.add(options.data);
        payload = {};
      default:
        throw StateError('Unexpected API request: $procedure');
    }
    return ResponseBody.fromString(jsonEncode(payload), 200, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType]
    });
  }

  @override
  void close({bool force = false}) {}
}

class _WidgetRepository extends MockDokployRepository {
  int writes = 0;

  @override
  Future<List<DeploymentModel>> deployments() async => [
        DeploymentModel(
          id: 'failed',
          service: 'Example application',
          serviceId: 'app-1',
          applicationId: 'app-1',
          status: HealthState.failed,
          createdAt: DateTime.utc(2026, 12, 5),
        )
      ];

  @override
  Future<DeploymentRollback?> rollbackTarget(
          String appId, String failureId) async =>
      DeploymentRollback(
        applicationId: appId,
        failedDeploymentId: failureId,
        targetDeploymentId: 'older',
        rollbackId: 'rb-7',
        image: 'app:v7',
        createdAt: DateTime.utc(2026, 12, 3),
      );

  @override
  Future<void> rollbackDeployment(DeploymentRollback target) async {
    expect(target.rollbackId, 'rb-7');
    writes++;
  }
}

class _Auth implements SensitiveOperationAuthorizer {
  bool allow = false;
  int calls = 0;

  @override
  Future<BiometricConfirmationResult> confirm({required String reason}) async {
    calls++;
    expect(reason, contains('Production'));
    return allow
        ? BiometricConfirmationResult.confirmed
        : BiometricConfirmationResult.denied;
  }
}

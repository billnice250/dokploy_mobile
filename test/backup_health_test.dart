import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:dokploy_mobile/core/providers.dart';
import 'package:dokploy_mobile/core/router.dart';
import 'package:dokploy_mobile/data/dokploy_api.dart';
import 'package:dokploy_mobile/data/real_repository.dart';
import 'package:dokploy_mobile/domain/failures.dart';
import 'package:dokploy_mobile/domain/models.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('selects the newest nonempty control-plane archive across locations',
      () async {
    final fixture = _BackupAdapter();
    final messages = <String>[];
    final original = debugPrint;
    debugPrint = (message, {wrapWidth}) => messages.add(message ?? '');
    addTearDown(() => debugPrint = original);

    final health = await _repository(fixture).backupHealth();

    expect(health.state, BackupHealthState.archiveFound);
    expect(health.latest!.modifiedAt, DateTime.utc(2025, 11, 28, 4));
    expect(health.latest!.sizeBytes, 1048576);
    expect(health.latest!.encrypted, isTrue);
    expect(health.incomplete, isFalse);
    expect(fixture.backupIds, ['_panel-a', '-panel-b']);
    expect(fixture.requests.every((r) => r.method == 'GET'), isTrue);
    expect(fixture.requests.every((r) => !r.followRedirects), isTrue);
    final log = messages.join('\n');
    expect(log, isNot(contains('fixture-storage-secret')));
    expect(log, isNot(contains('fixture-user-key')));
    expect(log, isNot(contains('webserver-backup')));
    expect(log, isNot(contains('_panel-a')));
  });

  test('keeps archive evidence when another destination cannot be checked',
      () async {
    final fixture = _BackupAdapter()..failedIds.add('-panel-b');
    final health = await _repository(fixture).backupHealth();
    expect(health.state, BackupHealthState.archiveFound);
    expect(health.latest!.modifiedAt, DateTime.utc(2025, 11, 26, 4));
    expect(health.incomplete, isTrue);
  });

  test('distinguishes no configured job, empty storage, and unknown metadata',
      () async {
    final fixture = _BackupAdapter()..includeConfigurations = false;
    final repository = _repository(fixture);
    expect((await repository.backupHealth()).state,
        BackupHealthState.noConfiguration);
    expect(fixture.backupIds, isEmpty);

    fixture
      ..includeConfigurations = true
      ..metadata.clear();
    expect(
        (await repository.backupHealth()).state, BackupHealthState.noArchive);

    fixture.metadata['_panel-a'] = [_archive('28', size: 0)];
    expect(
        (await repository.backupHealth()).state, BackupHealthState.unavailable);
    fixture.metadata['_panel-a'] = [_archive('28', modifiedAt: '2025-11-28')];
    expect(
        (await repository.backupHealth()).state, BackupHealthState.unavailable);
  });

  test('denied inventory and untrusted transport do not query storage',
      () async {
    final fixture = _BackupAdapter()..inventoryStatus = 403;
    await expectLater(
      _repository(fixture).backupHealth(),
      throwsA(isA<DokployFailure>().having(
          (failure) => failure.kind, 'kind', DokployFailureKind.forbidden)),
    );
    expect(fixture.backupIds, isEmpty);
    fixture.requests.clear();
    await expectLater(
      _repository(fixture, url: 'http://dokploy.example.test').backupHealth(),
      throwsA(isA<DokployFailure>().having(
          (failure) => failure.kind, 'kind', DokployFailureKind.tlsFailure)),
    );
    expect(fixture.requests, isEmpty);
  });

  testWidgets('Operations Backups shows read-only health and refreshes',
      (tester) async {
    final adapter = _BackupAdapter();
    final repo = _repository(adapter);
    // Keep the entry point test isolated from unrelated permission probing.
    router.go('/operations');
    await tester.pumpWidget(ProviderScope(
      overrides: [
        repositoryProvider.overrideWith((ref) => repo),
        capabilitiesProvider.overrideWith((ref) async => CapabilitySet.core),
        currentInstanceProvider.overrideWith(
          (ref) => const DokployInstance(
            id: 'testing',
            name: 'Test panel',
            baseUrl: 'https://dokploy.example.test',
          ),
        ),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    await tester.pumpAndSettle();
    expect(adapter.requests, isEmpty);
    await tester.tap(find.text('Backups'));
    await tester.pumpAndSettle();
    expect(find.text('Latest archive found'), findsOneWidget);
    expect(find.textContaining('not that it can be restored'), findsOneWidget);
    expect(find.textContaining('Encrypted archive'), findsOneWidget);
    expect(find.text('Run backup now'), findsNothing);

    adapter.metadata.clear();
    await tester.tap(find.byTooltip('Check backup storage'));
    await tester.pumpAndSettle();
    expect(find.text('No archive found'), findsOneWidget);
    expect(find.text('Latest archive found'), findsNothing);
    expect(adapter.requests.every((r) => r.method == 'GET'), isTrue);
  });
}

RealDokployRepository _repository(_BackupAdapter adapter,
        {String url = 'https://dokploy.example.test'}) =>
    RealDokployRepository(
      DokployApi(baseUrl: url, apiKey: 'fixture-api-key', adapter: adapter),
    );

Map<String, dynamic> _archive(String day,
        {int size = 1048576, String? modifiedAt, bool encrypted = false}) =>
    {
      'Name':
          'webserver-backup-2025-11-${day}T04-00-00-000Z.zip${encrypted ? '.bin' : ''}',
      'Size': size,
      'ModTime': modifiedAt ?? '2025-11-${day}T04:00:00.000000000Z',
      'IsDir': false,
    };

class _BackupAdapter implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  final backupIds = <String>[];
  final failedIds = <String>{};
  var includeConfigurations = true;
  var inventoryStatus = 200;
  final metadata = <String, List<Map<String, dynamic>>>{
    '_panel-a': [
      _archive('26'),
      {..._archive('29'), 'Name': 'application-database.sql.gz'},
    ],
    '-panel-b': [_archive('28', encrypted: true), _archive('25')],
  };

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    if (options.path == 'user.getBackups') {
      return _response({
        'apiKeys': ['fixture-user-key'],
        'backups': [
          if (includeConfigurations) ...[
            {
              'backupId': '_panel-a',
              'databaseType': 'web-server',
              'destination': {'secretAccessKey': 'fixture-storage-secret'},
            },
            {'backupId': '-panel-b', 'databaseType': 'web-server'},
          ],
          {'backupId': 'other-database', 'databaseType': 'postgres'},
        ],
      }, inventoryStatus);
    }
    if (options.path == 'trpc/backup.listBackupFilesByBackupId') {
      final input = jsonDecode(options.queryParameters['input'] as String);
      final id = input['json']['backupId'] as String;
      backupIds.add(id);
      if (failedIds.contains(id)) {
        return _response({'message': 'fixture-storage-secret'}, 403);
      }
      return _response({
        'result': {
          'data': {'json': metadata[id] ?? []},
        },
      });
    }
    throw StateError('Unexpected fixture request: ${options.path}');
  }

  ResponseBody _response(Object data, [int status = 200]) =>
      ResponseBody.fromString(
        jsonEncode(data),
        status,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType]
        },
      );

  @override
  void close({bool force = false}) {}
}

import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dokploy_mobile/core/biometric_confirmation.dart';
import 'package:dokploy_mobile/core/providers.dart';
import 'package:dokploy_mobile/core/router.dart';
import 'package:dokploy_mobile/data/dokploy_api.dart';
import 'package:dokploy_mobile/data/mock_repository.dart';
import 'package:dokploy_mobile/data/real_repository.dart';
import 'package:dokploy_mobile/domain/dokploy_update.dart';
import 'package:dokploy_mobile/domain/failures.dart';
import 'package:dokploy_mobile/domain/models.dart';
import 'package:dokploy_mobile/screens/dokploy_update.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('uses the documented API without a target, redirects, or retry',
      () async {
    final adapter = _UpdateAdapter();
    final repository = RealDokployRepository(DokployApi(
      baseUrl: 'https://dokploy.example.test',
      apiKey: 'fixture-key',
      adapter: adapter,
    ));
    final status = await repository.dokployUpdate();
    expect(status.installed.toString(), 'v0.31.9');
    expect(status.latest.toString(), 'v0.31.12');
    expect(status.available, isTrue);
    await repository.upgradeDokploy();
    expect(
      adapter.requests.map((request) => (request.method, request.path)),
      [
        ('GET', 'settings.getDokployVersion'),
        ('POST', 'settings.getUpdateData'),
        ('POST', 'settings.updateServer'),
      ],
    );
    expect(adapter.requests.last.queryParameters, isEmpty);
    expect(adapter.requests.last.data, isEmpty);
    expect(
        adapter.requests.every((request) => !request.followRedirects), isTrue);
    adapter.failureStatus = 503;
    await expectLater(
        repository.upgradeDokploy(), throwsA(isA<DokployFailure>()));
    expect(adapter.requests.where((r) => r.path == 'settings.updateServer'),
        hasLength(2));
  });

  test('refuses to submit an upgrade over HTTP', () async {
    final adapter = _UpdateAdapter();
    final repository = RealDokployRepository(DokployApi(
      baseUrl: 'http://dokploy.example.test',
      apiKey: 'fixture-key',
      adapter: adapter,
    ));
    await expectLater(
        repository.upgradeDokploy(), throwsA(isA<DokployFailure>()));
    expect(adapter.requests, isEmpty);
  });

  test('rejects arbitrary tags, prereleases, and downgrades', () {
    for (final tag in [
      'latest',
      'canary',
      'v0.31.12-beta.1',
      'v0.31.12/../../other'
    ]) {
      expect(DokployVersion.parse(tag), isNull);
    }
    final status = DokployUpdate(
      installed: DokployVersion.parse('v0.32.0'),
      latest: DokployVersion.parse('v0.31.12'),
      offered: true,
    );
    expect(status.available, isFalse);
  });

  testWidgets('Power tools checks version and confirms the upgrade only once',
      (tester) async {
    final repo = _UpdateRepository();
    final auth = _Auth();
    router.go('/operations');
    await tester.pumpWidget(ProviderScope(
      overrides: [
        currentInstanceProvider.overrideWith((ref) => _instance),
        repositoryProvider.overrideWith((ref) => repo),
        sensitiveOperationAuthorizerProvider.overrideWithValue(auth),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    await tester.pumpAndSettle();
    final tile = find.text('Dokploy updates');
    await tester.scrollUntilVisible(tile, 180);
    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(find.text('v0.31.9'), findsOneWidget);
    expect(find.text('v0.31.12'), findsOneWidget);
    expect(repo.upgrades, 0);

    await tester.tap(find.text('Upgrade Dokploy'));
    await tester.pumpAndSettle();
    expect(find.textContaining('https://dokploy.example.test'), findsWidgets);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(repo.upgrades, 0);
    expect(auth.calls, 0);

    auth.result = BiometricConfirmationResult.denied;
    await _confirmUpgrade(tester);
    expect(repo.upgrades, 0);
    expect(auth.calls, 1);
    await tester.pump(const Duration(seconds: 8));
    await tester.pumpAndSettle();

    auth.result = BiometricConfirmationResult.confirmed;
    repo.failure = const DokployFailure(
      kind: DokployFailureKind.timeout,
      operation: 'test',
      message: 'Fixture timeout',
    );
    await _confirmUpgrade(tester);
    expect(repo.upgrades, 1);
    expect(find.text('Upgrade Dokploy'), findsNothing);
    expect(find.textContaining('could not be confirmed'), findsOneWidget);

    await tester.ensureVisible(find.text('Check version'));
    await tester.tap(find.text('Check version'));
    await tester.pumpAndSettle();
    expect(find.text('Upgrade Dokploy'), findsNothing);
    expect(repo.upgrades, 1);

    repo.installed = '0.31.12';
    await tester.ensureVisible(find.text('Check version'));
    await tester.tap(find.text('Check version'));
    await tester.pumpAndSettle();
    expect(find.text('Dokploy is now reporting v0.31.12.'), findsOneWidget);
    expect(repo.upgrades, 1);
  });

  testWidgets('Home opens update details without submitting an upgrade',
      (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final repo = _UpdateRepository();
    final container = await _pumpHome(tester, repo);
    final banner = find.text('Dokploy update available');

    expect(banner, findsOneWidget);
    expect(find.text('Installed v0.31.9 · Latest v0.31.12'), findsOneWidget);
    await tester.tap(banner);
    await _pumpHomeFrame(tester);
    expect(find.byType(DokployUpdateScreen), findsOneWidget);
    expect(repo.upgrades, 0);

    router.pop();
    await _pumpHomeFrame(tester);
    container.read(pendingDokployUpgradesProvider.notifier).state = {
      dokployUpdateInstanceKey(_instance): DokployVersion.parse(repo.latest)!,
    };
    await _pumpHomeFrame(tester);
    expect(banner, findsNothing);
    expect(repo.upgrades, 0);
  });

  testWidgets('Home hides the banner for current, failed, and demo checks',
      (tester) async {
    final repo = _UpdateRepository()..installed = '0.31.12';
    final container = await _pumpHome(tester, repo);
    final banner = find.text('Dokploy update available');
    expect(banner, findsNothing);
    expect(repo.checks, 1);

    repo.installed = '0.31.9';
    final refresh = tester
        .widget<RefreshIndicator>(find.byType(RefreshIndicator))
        .onRefresh();
    await _pumpHomeFrame(tester);
    await refresh;
    expect(banner, findsOneWidget);
    expect(repo.checks, 2);

    container.read(repositoryProvider.notifier).state = _UpdateRepository()
      ..statusFailure = true;
    await _pumpHomeFrame(tester);
    expect(banner, findsNothing);

    container.read(currentInstanceProvider.notifier).state = demoInstance;
    container.read(repositoryProvider.notifier).state = repo;
    await _pumpHomeFrame(tester);
    expect(banner, findsNothing);
    expect(repo.checks, 2);
  });

  testWidgets('a changed release requires a fresh confirmation',
      (tester) async {
    final repo = _UpdateRepository();
    await tester.pumpWidget(ProviderScope(
      overrides: [
        currentInstanceProvider.overrideWith((ref) => _instance),
        repositoryProvider.overrideWith((ref) => repo),
        sensitiveOperationAuthorizerProvider.overrideWithValue(_Auth()),
      ],
      child: const MaterialApp(home: DokployUpdateScreen()),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upgrade Dokploy'));
    await tester.pumpAndSettle();
    repo.latest = 'v0.31.13';
    await tester.tap(find.text('Confirm upgrade'));
    await tester.pumpAndSettle();
    expect(repo.upgrades, 0);
    expect(find.text('v0.31.13'), findsOneWidget);
    expect(find.textContaining('version information changed'), findsOneWidget);
  });
}

const _instance = DokployInstance(
  id: 'testing',
  name: 'Test panel',
  baseUrl: 'https://dokploy.example.test',
);

Future<ProviderContainer> _pumpHome(
  WidgetTester tester,
  _UpdateRepository repo,
) async {
  final container = ProviderContainer(
    overrides: [
      currentInstanceProvider.overrideWith((ref) => _instance),
      repositoryProvider.overrideWith((ref) => repo),
      notificationHistoryProvider.overrideWith((ref, id) async => []),
      liveControlPlaneMetricsProvider
          .overrideWith((ref) => const Stream.empty()),
    ],
  );
  addTearDown(container.dispose);
  router.go('/');
  await tester.pumpWidget(UncontrolledProviderScope(
    container: container,
    child: MaterialApp.router(routerConfig: router),
  ));
  await _pumpHomeFrame(tester);
  return container;
}

Future<void> _pumpHomeFrame(WidgetTester tester) async {
  // Home can keep animating while waiting for the first live metrics sample.
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 600));
  await tester.pump();
}

Future<void> _confirmUpgrade(WidgetTester tester) async {
  await tester.tap(find.text('Upgrade Dokploy'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Confirm upgrade'));
  await tester.pumpAndSettle();
}

class _UpdateAdapter implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  int? failureStatus;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    final Object body = switch (options.path) {
      'settings.getDokployVersion' => '0.31.9',
      'settings.getUpdateData' => {
          'latestVersion': 'v0.31.12',
          'updateAvailable': true
        },
      'settings.updateServer' => true,
      _ => throw StateError('Unexpected fixture request'),
    };
    return ResponseBody.fromString(
      jsonEncode(body),
      failureStatus ?? 200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType]
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _UpdateRepository extends MockDokployRepository {
  String installed = '0.31.9';
  String latest = 'v0.31.12';
  int upgrades = 0;
  int checks = 0;
  bool statusFailure = false;
  DokployFailure? failure;

  @override
  Future<DokployUpdate> dokployUpdate() async {
    checks++;
    if (statusFailure) throw StateError('Fixture connection lost');
    return DokployUpdate(
      installed: DokployVersion.parse(installed),
      latest: DokployVersion.parse(latest),
      offered: true,
    );
  }

  @override
  Future<void> upgradeDokploy() async {
    upgrades++;
    if (failure case final failure?) throw failure;
  }
}

class _Auth implements SensitiveOperationAuthorizer {
  int calls = 0;
  BiometricConfirmationResult result = BiometricConfirmationResult.confirmed;

  @override
  Future<BiometricConfirmationResult> confirm({required String reason}) async {
    calls++;
    return result;
  }
}

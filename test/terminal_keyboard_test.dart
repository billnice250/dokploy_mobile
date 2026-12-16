import 'dart:async';

import 'package:dokploy_mobile/core/providers.dart';
import 'package:dokploy_mobile/data/mock_repository.dart';
import 'package:dokploy_mobile/domain/terminal_session.dart';
import 'package:dokploy_mobile/screens/terminal.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets(
      'terminal keyboard stays usable on a narrow ${platform.name} phone',
      (tester) async {
        tester.view.physicalSize = const Size(360, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetViewInsets);

        final repository = _RecordingTerminalRepository();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [repositoryProvider.overrideWith((ref) => repository)],
            child: MaterialApp(
              theme: ThemeData(platform: platform),
              home: const TerminalScreen(title: 'SSH', serverId: 'demo'),
            ),
          ),
        );
        expect(tester.testTextInput.hasAnyClients, isFalse);
        await tester.tap(find.text('Connect'));
        await tester.pumpAndSettle();
        expect(tester.testTextInput.hasAnyClients, isTrue);

        // xterm seeds the IME with two characters so it can observe a
        // software Backspace even when the shell owns the command line.
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: '  echo Résumé',
            selection: TextSelection.collapsed(offset: 13),
          ),
        );
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: ' ',
            selection: TextSelection.collapsed(offset: 1),
          ),
        );
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: '  \n',
            selection: TextSelection.collapsed(offset: 3),
          ),
        );

        tester.view.viewInsets = const FakeViewPadding(bottom: 300);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Tab'));
        await tester.tap(find.byTooltip('Up arrow'));
        repository.session.sendOutput('\x1b[?1h');
        await tester.pump();
        await tester.tap(find.byTooltip('Up arrow'));
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        expect(tester.testTextInput.hasAnyClients, isTrue);

        // The toggle stays reachable without scrolling the terminal keys.
        await tester.tap(find.byTooltip('Hide keyboard'));
        await tester.pumpAndSettle();
        expect(tester.testTextInput.hasAnyClients, isFalse);
        tester.view.resetViewInsets();
        await tester.pumpAndSettle();
        await tester.tap(find.text('Tab'));
        expect(tester.testTextInput.hasAnyClients, isFalse);
        await tester.tap(find.byTooltip('Show keyboard'));
        await tester.pumpAndSettle();
        expect(tester.testTextInput.hasAnyClients, isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.backspace);

        expect(repository.session.writes, [
          'echo Résumé',
          '\x7f',
          '\r',
          '\t',
          '\x1b[A',
          '\x1bOA',
          '\x1bOB',
          '\t',
          '\x7f',
        ]);
        await tester.tap(find.text('Disconnect'));
        await tester.pumpAndSettle();
        expect(tester.testTextInput.hasAnyClients, isFalse);
        expect(tester.takeException(), isNull);
      },
    );
  }
}

class _RecordingTerminalRepository extends MockDokployRepository {
  final session = _RecordingTerminal();

  @override
  Future<TerminalSession> openTerminal({
    String? serverId,
    String? containerId,
    String? serviceId,
    String username = 'root',
    int port = 22,
  }) async =>
      session;
}

class _RecordingTerminal implements TerminalSession {
  final _output = StreamController<String>();
  final writes = <String>[];

  @override
  Stream<String> get output => _output.stream;

  void sendOutput(String data) => _output.add(data);

  @override
  void write(String data) => writes.add(data);

  @override
  void resize(int columns, int rows) {}

  @override
  Future<void> close() => _output.close();
}

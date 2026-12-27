import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xterm/xterm.dart';
import '../core/providers.dart';
import '../core/biometric_confirmation.dart';
import '../domain/terminal_session.dart';
import '../domain/failures.dart';

class TerminalScreen extends ConsumerStatefulWidget {
  const TerminalScreen({
    super.key,
    required this.title,
    this.serverId,
    this.containerId,
    this.serviceId,
  });
  final String title;
  final String? serverId;
  final String? containerId;
  final String? serviceId;
  @override
  ConsumerState<TerminalScreen> createState() => _TerminalScreenState();
}

class _TerminalScreenState extends ConsumerState<TerminalScreen>
    with WidgetsBindingObserver {
  final _terminal = _SshTerminal();
  bool _hasReceivedOutput = false;
  final _terminalViewKey = GlobalKey<TerminalViewState>();
  final _terminalFocus = FocusNode(debugLabel: 'SSH terminal');
  final _username = TextEditingController(text: 'root');
  final _port = TextEditingController(text: '22');
  TerminalSession? _session;
  StreamSubscription<String>? _subscription;
  bool _connecting = false;
  String _status = 'Disconnected';
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _terminal.onOutput = (data) => _session?.write(data);
    _terminal.onResize =
        (cols, rows, width, height) => _session?.resize(cols, rows);
  }

  Future<void> _disconnect() async {
    _generation++;
    _terminalViewKey.currentState?.closeKeyboard();
    _terminalFocus.unfocus();
    final session = _session;
    _session = null;
    final subscription = _subscription;
    _subscription = null;
    if (mounted) {
      setState(() {
        _connecting = false;
        _status = 'Disconnected';
      });
    }
    await subscription?.cancel();
    await session?.close();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) unawaited(_disconnect());
  }

  Future<void> _connect() async {
    final port = int.tryParse(_port.text);
    if (widget.serverId == null &&
        widget.containerId == null &&
        (port == null ||
            port < 1 ||
            port > 65535 ||
            _username.text.trim().isEmpty)) {
      setState(() => _status = 'Enter a username and a port from 1 to 65535.');
      return;
    }
    final repository = ref.read(repositoryProvider);
    final authorized = ref.read(currentInstanceProvider).demo ||
        await confirmSensitiveOperation(
          context,
          ref,
          reason: 'Open an interactive shell on ${widget.title}.',
        );
    if (!authorized || !mounted || repository != ref.read(repositoryProvider)) {
      return;
    }
    final generation = ++_generation;
    setState(() {
      _connecting = true;
      _status = 'Connecting…';
      _hasReceivedOutput = false;
    });
    try {
      final session = await repository.openTerminal(
        serverId: widget.serverId,
        containerId: widget.containerId,
        serviceId: widget.serviceId,
        username: _username.text.trim(),
        port: port ?? 22,
      );
      if (!mounted || generation != _generation) {
        await session.close();
        return;
      }
      _session = session;
      _subscription = session.output.listen(
        (data) {
          if (!mounted || generation != _generation) return;
          _terminal.write(data);
          if (!_hasReceivedOutput && data.isNotEmpty) {
            setState(() => _hasReceivedOutput = true);
          }
        },
        onError: (_) => _ended(
          'Connection failed. Check terminal permissions and server availability.',
        ),
        onDone: () => _ended(
          'Session closed. Check your account and API key permissions if no shell appeared.',
        ),
      );
      session.resize(_terminal.viewWidth, _terminal.viewHeight);
      setState(() {
        _connecting = false;
        _status = 'Connected';
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !identical(_session, session)) return;
        if (_isMobile) {
          _terminalViewKey.currentState?.requestKeyboard();
        } else {
          _terminalFocus.requestFocus();
        }
      });
    } catch (error) {
      if (mounted && generation == _generation) {
        setState(() {
          _connecting = false;
          _status = error is DokployFailure &&
                  (error.kind == DokployFailureKind.unauthorized ||
                      error.kind == DokployFailureKind.forbidden)
              ? 'Terminal access denied. Dokploy 0.32 requires a full-access API key for WebSocket shells.'
              : 'Unable to connect. Check terminal permissions and server availability.';
        });
      }
    }
  }

  bool get _isMobile =>
      Theme.of(context).platform == TargetPlatform.iOS ||
      Theme.of(context).platform == TargetPlatform.android;

  void _ended(String message) {
    _generation++;
    _terminalViewKey.currentState?.closeKeyboard();
    _terminalFocus.unfocus();
    final session = _session;
    _session = null;
    final subscription = _subscription;
    _subscription = null;
    unawaited(subscription?.cancel());
    unawaited(session?.close());
    if (mounted) {
      setState(() {
        _connecting = false;
        _status = message;
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _generation++;
    unawaited(_subscription?.cancel());
    unawaited(_session?.close());
    _username.dispose();
    _port.dispose();
    _terminalFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(repositoryProvider, (_, next) => unawaited(_disconnect()));
    final connected = _session != null;
    final keyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    return Scaffold(
      resizeToAvoidBottomInset: true,
      appBar: AppBar(
        title: Text(widget.title),
        actions: [
          TextButton(
            onPressed: _connecting
                ? null
                : _session == null
                    ? _connect
                    : _disconnect,
            child: Text(_session == null ? 'Connect' : 'Disconnect'),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            if (_session == null &&
                widget.serverId == null &&
                widget.containerId == null)
              Padding(
                padding: const EdgeInsets.all(16),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _username,
                        decoration: const InputDecoration(
                          labelText: 'SSH username',
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    SizedBox(
                      width: 110,
                      child: TextField(
                        controller: _port,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          labelText: 'SSH port',
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: Row(
                children: [
                  Icon(
                    Icons.circle,
                    size: 9,
                    color: _session == null ? Colors.orange : Colors.green,
                  ),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Text(
                      _status,
                      maxLines: 4,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelLarge,
                    ),
                  ),
                  if (_session != null)
                    const Text(
                      'LIVE',
                      style: TextStyle(
                        color: Colors.green,
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 1.1,
                      ),
                    ),
                ],
              ),
            ),
            Expanded(
              child: ColoredBox(
                color: const Color(0xFF101216),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(10),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: TerminalView(
                          _terminal,
                          key: _terminalViewKey,
                          focusNode: _terminalFocus,
                          readOnly: !connected,
                          deleteDetection: _isMobile,
                          keyboardType: TextInputType.multiline,
                          textStyle: const TerminalStyle(fontSize: 13),
                        ),
                      ),
                    ),
                    if (!connected || !_hasReceivedOutput)
                      IgnorePointer(
                        child: Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Text(
                              _connecting
                                  ? 'Opening terminal session…'
                                  : connected
                                      ? 'Waiting for shell output…'
                                      : 'Tap Connect to start a terminal session.',
                              textAlign: TextAlign.center,
                              style: const TextStyle(color: Colors.white70),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            if (connected)
              DecoratedBox(
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainer,
                  border: Border(
                    top: BorderSide(
                      color: Theme.of(context).colorScheme.outlineVariant,
                    ),
                  ),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Row(
                          children: [
                            _key('Tab', TerminalKey.tab),
                            _key('↑', TerminalKey.arrowUp, 'Up arrow'),
                            _key('↓', TerminalKey.arrowDown, 'Down arrow'),
                            _key('←', TerminalKey.arrowLeft, 'Left arrow'),
                            _key('→', TerminalKey.arrowRight, 'Right arrow'),
                            _key('Esc', TerminalKey.escape),
                            _key('Enter', TerminalKey.enter),
                            _key('⌫', TerminalKey.backspace, 'Backspace'),
                            _key('Ctrl-C', TerminalKey.keyC, null, true),
                            _key('Ctrl-D', TerminalKey.keyD, null, true),
                          ],
                        ),
                      ),
                    ),
                    if (_isMobile)
                      IconButton(
                        tooltip:
                            keyboardOpen ? 'Hide keyboard' : 'Show keyboard',
                        onPressed: () {
                          final view = _terminalViewKey.currentState;
                          if (keyboardOpen) {
                            view?.closeKeyboard();
                          } else {
                            view?.requestKeyboard();
                          }
                        },
                        icon: Icon(
                          keyboardOpen
                              ? Icons.keyboard_hide_outlined
                              : Icons.keyboard_outlined,
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _key(
    String label,
    TerminalKey key, [
    String? tooltip,
    bool ctrl = false,
  ]) {
    final button = TextButton(
      onPressed: () => _terminal.keyInput(key, ctrl: ctrl),
      style: TextButton.styleFrom(
        minimumSize: const Size(44, 44),
        padding: const EdgeInsets.symmetric(horizontal: 8),
      ),
      child: Text(label),
    );
    return tooltip == null ? button : Tooltip(message: tooltip, child: button);
  }
}

class _SshTerminal extends Terminal {
  _SshTerminal() : super(maxLines: 2000);

  @override
  bool keyInput(
    TerminalKey key, {
    bool shift = false,
    bool alt = false,
    bool ctrl = false,
  }) {
    // xterm 4.0 uses keypad mode for arrows. A shell app can set cursor
    // mode independently (DECCKM), for both touch and hardware arrows.
    if (!shift && !alt && !ctrl && cursorKeysMode != appKeypadMode) {
      final direction = switch (key) {
        TerminalKey.arrowUp => 'A',
        TerminalKey.arrowDown => 'B',
        TerminalKey.arrowRight => 'C',
        TerminalKey.arrowLeft => 'D',
        _ => null,
      };
      if (direction != null) {
        final prefix = cursorKeysMode ? '\x1bO' : '\x1b[';
        onOutput?.call('$prefix$direction');
        return true;
      }
    }
    return super.keyInput(key, shift: shift, alt: alt, ctrl: ctrl);
  }

  @override
  void textInput(String text) {
    // The IME can insert LF for Return. Route it like the Enter key without
    // changing control characters sent directly by a hardware keyboard.
    if (text == '\n') {
      keyInput(TerminalKey.enter);
    } else {
      super.textInput(text);
    }
  }
}

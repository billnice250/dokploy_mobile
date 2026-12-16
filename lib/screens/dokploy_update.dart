import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/biometric_confirmation.dart';
import '../core/providers.dart';
import '../domain/dokploy_update.dart';
import '../domain/failures.dart';

class DokployUpdateScreen extends ConsumerStatefulWidget {
  const DokployUpdateScreen({super.key});

  @override
  ConsumerState<DokployUpdateScreen> createState() =>
      _DokployUpdateScreenState();
}

class _DokployUpdateScreenState extends ConsumerState<DokployUpdateScreen> {
  DokployUpdate? _status;
  String? _notice;
  bool _checking = false;
  bool _confirming = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !ref.read(currentInstanceProvider).demo) _check();
    });
  }

  Future<void> _check() async {
    if (_checking || _confirming) return;
    final instance = ref.read(currentInstanceProvider);
    final repo = ref.read(repositoryProvider);
    final key = dokployUpdateInstanceKey(instance);
    bool sameInstance() =>
        mounted &&
        identical(ref.read(currentInstanceProvider), instance) &&
        identical(ref.read(repositoryProvider), repo);
    setState(() {
      _status = null;
      _notice = null;
      _checking = true;
    });
    try {
      final status = await ref.refresh(dokployUpdateProvider.future);
      if (!sameInstance()) return;
      final pending = ref.read(pendingDokployUpgradesProvider)[key];
      if (pending != null &&
          (status.installed?.compareTo(pending) ?? -1) >= 0) {
        _clearPending(key);
        _notice = 'Dokploy is now reporting ${status.installed}.';
      }
      setState(() => _status = status);
    } catch (_) {
      if (!sameInstance()) return;
      setState(() => _notice =
          'Could not check the version. Dokploy may be restarting, or this '
              'instance may not expose the update API.');
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  void _clearPending(String key) {
    final pending = ref.read(pendingDokployUpgradesProvider.notifier);
    pending.state = {...pending.state}..remove(key);
  }

  Future<void> _upgrade() async {
    final status = _status;
    final instance = ref.read(currentInstanceProvider);
    final repo = ref.read(repositoryProvider);
    final uri = Uri.tryParse(instance.baseUrl.trim());
    final key = dokployUpdateInstanceKey(instance);
    if (status == null ||
        !status.available ||
        instance.demo ||
        uri?.scheme != 'https' ||
        _checking ||
        _confirming ||
        ref.read(pendingDokployUpgradesProvider).containsKey(key)) {
      return;
    }
    bool sameInstance() =>
        mounted &&
        identical(ref.read(currentInstanceProvider), instance) &&
        identical(ref.read(repositoryProvider), repo);
    bool stillHere() =>
        sameInstance() && ModalRoute.of(context)?.isCurrent == true;
    setState(() {
      _confirming = true;
      _notice = null;
    });
    var sent = false;
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('Upgrade Dokploy?'),
          content: Text(
            '${instance.name} ($key) is running ${status.installed}. '
            'The latest release is ${status.latest}. Dokploy installs the '
            'latest release available when it runs the upgrade. The panel '
            'may briefly go offline. Make sure you have a recent backup.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('Confirm upgrade'),
            ),
          ],
        ),
      );
      if (!mounted || confirmed != true || !stillHere()) return;
      if (!await confirmSensitiveOperation(context, ref,
          reason: 'Upgrade Dokploy on ${instance.name}.')) {
        return;
      }
      if (!stillHere()) return;

      final fresh = await ref.refresh(dokployUpdateProvider.future);
      if (!stillHere()) return;
      setState(() => _status = fresh);
      if (!fresh.available ||
          fresh.installed!.compareTo(status.installed!) != 0 ||
          fresh.latest!.compareTo(status.latest!) != 0) {
        setState(() => _notice =
            'The version information changed. Review it before upgrading.');
        return;
      }
      final pending = ref.read(pendingDokployUpgradesProvider.notifier);
      if (pending.state.containsKey(key)) return;
      pending.state = {...pending.state, key: fresh.latest!};
      sent = true;
      await repo.upgradeDokploy();
      if (!stillHere()) return;
      setState(() => _notice =
          'Upgrade requested. Check the version after Dokploy reconnects.');
    } on DokployFailure catch (error) {
      if (!sameInstance()) return;
      final rejected = switch (error.kind) {
        DokployFailureKind.unauthorized ||
        DokployFailureKind.forbidden ||
        DokployFailureKind.notFound ||
        DokployFailureKind.unsupportedFeature ||
        DokployFailureKind.validation =>
          true,
        _ => false,
      };
      if (sent && rejected) _clearPending(key);
      setState(() => _notice = switch (error.kind) {
            DokployFailureKind.unauthorized ||
            DokployFailureKind.forbidden =>
              'A Dokploy admin API key is required to upgrade this instance.',
            DokployFailureKind.unsupportedFeature ||
            DokployFailureKind.notFound ||
            DokployFailureKind.validation =>
              'This installation does not support in-app upgrades. Use Dokploy’s manual update instructions.',
            _ when sent =>
              'The request could not be confirmed. Check the installed version before retrying.',
            _ => 'Could not recheck the version. No upgrade request was sent.',
          });
    } catch (_) {
      if (!sameInstance()) return;
      setState(() => _notice = sent
          ? 'The request could not be confirmed. Check the installed version before retrying.'
          : 'Could not recheck the version. No upgrade request was sent.');
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  Future<void> _releaseNotes(DokployVersion latest) async {
    try {
      if (await launchUrl(
        Uri.https('github.com', '/Dokploy/dokploy/releases/tag/$latest'),
        mode: LaunchMode.externalApplication,
      )) {
        return;
      }
    } catch (_) {
      // The install and check flows do not depend on the external browser.
    }
    if (mounted) setState(() => _notice = 'Could not open the release notes.');
  }

  @override
  Widget build(BuildContext context) {
    final instance = ref.watch(currentInstanceProvider);
    final currentKey = dokployUpdateInstanceKey(instance);
    final pending = ref.watch(pendingDokployUpgradesProvider)[currentKey];
    ref.listen(currentInstanceProvider, (previous, next) {
      if (identical(previous, next)) return;
      setState(() {
        _status = null;
        _notice = 'Instance changed. Check its version before upgrading.';
      });
    });
    ref.listen(repositoryProvider, (previous, next) {
      if (identical(previous, next)) return;
      setState(() {
        _status = null;
        _notice = 'Connection changed. Check its version before upgrading.';
      });
    });
    final canUpgrade = Uri.tryParse(instance.baseUrl.trim())?.scheme == 'https';
    final status = _status;
    final installed = status?.installed;
    final latest = status?.latest;

    return Scaffold(
      appBar: AppBar(title: const Text('Dokploy updates')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(instance.name, style: Theme.of(context).textTheme.titleLarge),
          if (!instance.demo) Text(currentKey),
          const SizedBox(height: 12),
          const Text(
              'Updates Dokploy itself, not the host OS, Docker engine, or apps.'),
          const SizedBox(height: 12),
          if (instance.demo)
            const Text('Updates are not available in demo mode.')
          else ...[
            if (_checking) const LinearProgressIndicator(),
            ListTile(
                title: const Text('Installed version'),
                trailing: Text(installed?.toString() ?? 'Unknown')),
            ListTile(
                title: const Text('Latest release'),
                trailing: Text(latest?.toString() ?? 'Unavailable')),
            if (status != null && latest == null && pending == null)
              const Text(
                  'Dokploy did not report an available release. Managed, non-stable, and unsupported installations may not offer in-app upgrades.'),
            if (status != null &&
                installed != null &&
                latest != null &&
                installed.compareTo(latest) >= 0 &&
                pending == null)
              const Text('No newer stable release reported.'),
            if (pending != null)
              Text(
                  'Waiting to verify $pending. Check the installed version after Dokploy reconnects. If it stays unchanged, verify the upgrade in the Dokploy panel before trying again.'),
            if (_notice != null) ...[
              const SizedBox(height: 12),
              Text(_notice!),
            ],
            if (latest != null)
              OutlinedButton(
                onPressed: () => _releaseNotes(latest),
                child: const Text('Release notes'),
              ),
            OutlinedButton(
              onPressed: _checking || _confirming ? null : _check,
              child: const Text('Check version'),
            ),
            if (!canUpgrade)
              const Text('Connect over HTTPS to upgrade from DployGo.')
            else if (status?.available == true && pending == null)
              FilledButton(
                onPressed: _checking || _confirming ? null : _upgrade,
                child: const Text('Upgrade Dokploy'),
              ),
          ],
        ],
      ),
    );
  }
}

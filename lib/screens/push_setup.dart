import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/providers.dart';
import '../core/push_notifications.dart';
import '../data/push_gateway.dart';
import '../data/real_repository.dart';
import '../domain/models.dart';

class PushSetupCard extends ConsumerStatefulWidget {
  const PushSetupCard({super.key, required this.instance});
  final DokployInstance instance;
  @override
  ConsumerState<PushSetupCard> createState() => _PushSetupCardState();
}

class _PushSetupCardState extends ConsumerState<PushSetupCard> {
  final _custom = TextEditingController();
  final _enrollment = TextEditingController();
  final _projectIds = <String>{};
  bool _specificProjects = false;
  final _store = const PushRegistrationStore();
  PushGateway? _gateway;
  GatewayDevice? _device;
  GatewaySubscription? _sub;
  String? _notice;
  Map<String, dynamic>? _status;
  bool _busy = false;
  bool _advanced = false;
  bool _failed = true;
  bool _deployed = false;
  bool _database = true;
  bool _backup = true;
  bool _volume = true;
  bool _restart = false;
  bool _cleanup = false;
  bool _threshold = true;
  Set<String> _criticalDraft = {};
  Set<String> _criticalConfirmed = {};
  bool _policyLoaded = false;
  bool _manualEventsVerified = false;

  Set<String> get _eligibleCriticalEvents => {
    if (_failed) 'deployment_failure',
    if (_database) 'database_backup_failure',
    if (_volume) 'volume_backup_failure',
    if (_backup) 'dokploy_backup_failure',
    if (_threshold) ...{'server_cpu_threshold', 'server_memory_threshold'},
  };

  void _acceptPolicy(Map<String, dynamic> status) {
    _status = status;
    try {
      final events = decodeCriticalEvents(status['criticalEvents']);
      _criticalConfirmed = events;
      _criticalDraft = Set<String>.of(events);
      _policyLoaded = true;
    } on PushSetupException {
      _policyLoaded = false;
      _criticalDraft = Set<String>.of(_criticalConfirmed);
    }
  }

  void _changeEvents(VoidCallback action) => setState(() {
    action();
    _criticalDraft = _criticalDraft.intersection(_eligibleCriticalEvents);
  });

  bool get _policyChanged =>
      _criticalConfirmed.length != _criticalDraft.length ||
      !_criticalConfirmed.containsAll(_criticalDraft);


  @override
  void initState() {
    super.initState();
    _load();
  }
  @override
  void dispose() {
    _custom.dispose();
    _enrollment.dispose();
    super.dispose();
  }

  bool _active(String id) => mounted && ref.read(currentInstanceProvider).id == id;

  Future<void> _load() async {
    if (widget.instance.demo) return;
    final id = widget.instance.id;
    try {
      final gateway = PushGateway();
      final device = await _store.device(gateway);
      final sub = await _store.subscription(gateway, id);
      if (sub != null) gateway.validateSubscription(sub);
      if (!_active(id)) return;
      setState(() {
        _gateway = gateway; _device = device; _sub = sub;
        if (sub?.destination != null && sub?.destination != sub?.webhookUrl) {
          _advanced = true;
          _custom.text = sub!.destination!;
        }
      });
      if (device != null && sub != null) {
        try {
          final status = await gateway.status(device, sub);
          if (_active(id)) setState(() => _acceptPolicy(status));
        } catch (_) {
          if (_active(id)) setState(() => _notice = 'Gateway unreachable. Delivery settings are unchanged.');
        }
      }
    } catch (_) {
      if (_active(id)) setState(() => _notice = 'Push settings unavailable. Check your delivery settings.');
    }
  }

  Future<void> _run(Future<void> Function(String) action) async {
    if (_busy || widget.instance.demo) return;
    final id = widget.instance.id;
    setState(() { _busy = true; _notice = null; });
    try {
      await action(id);
    } on PushSetupException catch (error) {
      if (_active(id)) setState(() => _notice = error.message);
    } catch (_) {
      if (_active(id)) setState(() => _notice = 'Could not complete push setup. Check your delivery settings.');
    } finally {
      if (_active(id)) setState(() => _busy = false);
    }
  }

  Map<String, dynamic> _configuration(GatewaySubscription sub, String endpoint) => {
    'endpoint': endpoint,
    'headers': {'Authorization': 'Bearer ${sub.deliveryToken}'},
  };

  Future<void> _enable(String id) async {
    final gateway = _gateway ?? PushGateway();
    final repository = ref.read(repositoryProvider);
    final useCustom = _advanced && _custom.text.trim().isNotEmpty;
    final override = useCustom ? securePushUrl(_custom.text).toString() : null;
    final deviceToken = await PushNotifications.instance.requestToken();
    if (!_active(id)) return;
    final enrollment = _enrollment.text.trim();
    _enrollment.clear();
    var device = _device ?? await _store.device(gateway);
    if (device == null) {
      device = await gateway.register(deviceToken, Platform.isIOS ? 'ios' : 'android', enrollmentToken: enrollment);
      try {
        await _store.saveDevice(gateway, device);
      } catch (_) {
        try { await gateway.revokeDevice(device); } catch (_) {}
        rethrow;
      }
    } else {
      await PushNotifications.instance.refreshDevice(gateway, device, deviceToken);
    }
    if (!_active(id)) return;
    var sub = _sub ?? await _store.subscription(gateway, id);
    if (sub == null) {
      // No server URLs, user names or Dokploy API keys are sent to the gateway.
      sub = await gateway.create(device, 'Dokploy alerts',
          criticalEvents: _criticalDraft.intersection(_eligibleCriticalEvents));
      try {
        await _store.saveSubscription(gateway, id, sub);
      } catch (_) {
        try { await gateway.revoke(device, sub); } catch (_) {}
        rethrow;
      }
    }
    if (!_active(id)) return;
    gateway.validateSubscription(sub);
    final endpoint = override ?? sub.webhookUrl;
    final name = 'DployGo ${sub.id}';
    final staged = sub.configured(endpoint, name, installed: false,
      eligibleCriticalEvents: _eligibleCriticalEvents);
    await _store.saveSubscription(gateway, id, staged);
    if (!_active(id)) return;
    setState(() { _gateway = gateway; _device = device; _sub = staged; });
    unawaited(PushNotifications.instance.restore());
    try {
      final status = await gateway.status(device, sub);
      if (_active(id)) setState(() => _acceptPolicy(status));
    } catch (_) {
      // The subscription exists, but do not claim a policy until read back.
    }
    if (!_active(id)) return;
    if (repository is! RealDokployRepository || sub.installed) return;
    try {
      // A test is not a mutation. Create only once and never retry automatically.
      final config = _configuration(sub, endpoint);
      await repository.api.notificationRequest('notification.testCustomConnection', config);
      if (!_active(id)) return;
      await repository.api.notificationRequest('notification.createCustom', {
        ...config, 'name': name, 'appBuildError': _failed, 'appDeploy': _deployed,
        'databaseBackup': _database, 'dokployBackup': _backup, 'volumeBackup': _volume,
        'dokployRestart': _restart, 'dockerCleanup': _cleanup, 'serverThreshold': _threshold,
        if (_specificProjects && _projectIds.isNotEmpty) 'projectIds': _projectIds.toList(),
      });
      final installed = staged.configured(endpoint, name);
      await _store.saveSubscription(gateway, id, installed);
      if (_active(id)) setState(() { _sub = installed; _notice = 'Webhook created. Check your phone for the test notification.'; });
    } catch (_) {
      if (_active(id)) setState(() => _notice =
        'Automatic setup unavailable or could not be confirmed. Check Dokploy Notifications before adding the webhook manually.');
    }
  }

  Future<void> _revoke(String id) async {
    final gateway = _gateway;
    final device = _device;
    final sub = _sub;
    if (gateway == null || device == null || sub == null) return;
    try {
      await gateway.revoke(device, sub);
    } on PushSetupException catch (error) {
      if (error.statusCode != 404 && error.statusCode != 410) rethrow;
      throw const PushSetupException(
        'Gateway could not confirm delivery revocation. Verify the registration with the gateway administrator before resetting it.',
      );
    }
    await _store.forgetSubscription(gateway, id);
    if (_active(id)) setState(() {
      _sub = null; _status = null; _policyLoaded = false;
      _criticalDraft = {}; _criticalConfirmed = {};
      _manualEventsVerified = false;
      _notice = 'Delivery revoked. Remove the DployGo webhook in Dokploy to stop unneeded requests.';
    });
  }

  Future<void> _reset(String id) async {
    final gateway = _gateway;
    final device = _device;
    if (gateway == null || device == null) return;
    try {
      await gateway.revokeDevice(device);
    } on PushSetupException catch (error) {
      if (error.statusCode != 401 && error.statusCode != 404 &&
          error.statusCode != 410) rethrow;
      if (!_active(id)) return;
      final revoked = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Verify old registration is revoked'),
          content: const Text('The gateway could not confirm revocation. Forget credentials only after the gateway administrator confirms the old registration is revoked. Otherwise a new registration may be denied and old alerts could still arrive.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
            TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('Already revoked')),
          ],
        ),
      );
      if (revoked != true) return;
    }
    await _store.forgetDevice(gateway);
    await PushNotifications.instance.disable();
    if (_active(id)) setState(() {
      _device = null; _sub = null; _status = null; _policyLoaded = false;
      _criticalDraft = {}; _criticalConfirmed = {};
      _manualEventsVerified = false;
      _notice = 'Push device reset. Remove previous Dokploy webhooks and enable push again for each instance.';
    });
  }

  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Copied. Treat delivery credentials as private.')));
  }

  Widget _switch(String title, bool value, ValueChanged<bool> changed) =>
      SwitchListTile.adaptive(title: Text(title), value: value, onChanged: _busy || _sub != null ? null : changed);

  Widget _criticalPolicy(GatewaySubscription? sub) {
    final eligible = sub == null ? _eligibleCriticalEvents : sub.eligibleCriticalEvents;
    final canEdit = !_busy && (sub == null || _policyLoaded);
    final manualConfirmation = sub != null &&
        (!sub.installed || eligible == null);
    final device = _device;
    final gateway = _gateway;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const SizedBox(height: 12),
      Text('Critical alerts', style: Theme.of(context).textTheme.titleSmall),
      const Text('Optional high-priority alerts. Android uses a separate high-importance notification channel; Do Not Disturb stays under system control. iOS uses Time Sensitive delivery unless Apple Critical Alerts are authorized. Polling remains normal priority.'),
      if (sub != null && !_policyLoaded)
        const Text('Policy not confirmed. Refresh gateway status to edit.'),
      if (manualConfirmation)
        CheckboxListTile(
          title: const Text('I enabled the selected event types in Dokploy'),
          subtitle: const Text('If a Dokploy event is disabled, the gateway cannot generate an alert.'),
          value: _manualEventsVerified,
          onChanged: canEdit ? (v) => setState(() => _manualEventsVerified = v == true) : null,
        ),
      for (final entry in criticalPushEvents.entries)
        CheckboxListTile(
          title: Text(entry.value),
          value: _criticalDraft.contains(entry.key),
          onChanged: canEdit && ((eligible?.contains(entry.key) ?? true) ||
              _criticalDraft.contains(entry.key)) &&
              (!manualConfirmation || _manualEventsVerified)
              ? (v) => setState(() {
                  if (v == true) {
                    _criticalDraft.add(entry.key);
                  } else {
                    _criticalDraft.remove(entry.key);
                  }
                })
              : null,
        ),
      if (sub != null)
        FilledButton.tonal(
          onPressed: !canEdit || !_policyChanged || device == null || gateway == null ||
              (manualConfirmation && !_manualEventsVerified)
              ? null : () => _run((id) async {
                  final requested = Set<String>.of(_criticalDraft);
                  try {
                    final status = await gateway.updateCriticalEvents(device, sub, requested);
                    if (_active(id)) setState(() {
                      _acceptPolicy(status);
                      _notice = 'Critical alert policy saved.';
                    });
                  } catch (_) {
                    if (_active(id)) setState(() {
                      _criticalDraft = Set<String>.of(_criticalConfirmed);
                      _policyLoaded = false;
                      _notice = 'Could not confirm changes. Last confirmed policy is shown; refresh status before retrying.';
                    });
                  }
                }),
          child: const Text('Save critical alerts'),
        ),
      if (sub == null)
        const Text('All critical categories start disabled. Only enabled Dokploy event types may be selected.'),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final sub = _sub;
    final gateway = _gateway;
    final device = _device;
    final configured = PushNotifications.instance.configured;
    final projects = _specificProjects ? ref.watch(projectsProvider) : null;
    return Card(child: Padding(
      padding: const EdgeInsets.all(14),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          const Icon(Icons.notifications_active_outlined),
          const SizedBox(width: 8),
          Expanded(child: Text('Reliable push', style: Theme.of(context).textTheme.titleMedium)),
          if (_busy) const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
        ]),
        const SizedBox(height: 8),
        const Text('Optional: Dokploy sends events to your chosen HTTPS receiver. The gateway delivers alerts via Apple/Google, even when the app is closed. No Dokploy API key is sent to the gateway.'),
        const SizedBox(height: 8),
        Text('Gateway: ${gateway?.base ?? defaultGatewayUrl}'),
        if (!configured) const Text('Push is not configured in this build. Local alerts remain available.'),
        if (widget.instance.demo) const Text('Connect a real instance to register push.'),
        if (sub == null && configured && !widget.instance.demo) ...[
          _switch('Build failed', _failed, (v) => _changeEvents(() => _failed = v)),
          _switch('App deployed', _deployed, (v) => _changeEvents(() => _deployed = v)),
          _switch('Database backup', _database, (v) => _changeEvents(() => _database = v)),
          _switch('Dokploy backup', _backup, (v) => _changeEvents(() => _backup = v)),
          _switch('Volume backup', _volume, (v) => _changeEvents(() => _volume = v)),
          _switch('Dokploy restarted', _restart, (v) => _changeEvents(() => _restart = v)),
          _switch('Docker cleanup', _cleanup, (v) => _changeEvents(() => _cleanup = v)),
          _switch('Server thresholds', _threshold, (v) => _changeEvents(() => _threshold = v)),
          _criticalPolicy(null),
          SwitchListTile.adaptive(title: const Text('Limit to specific projects'),
            subtitle: const Text('Dokploy 0.32+: infrastructure-wide events remain global.'),
            value: _specificProjects, onChanged: _busy ? null : (v) => setState(() => _specificProjects = v)),
          if (projects != null) projects.when(
            data: (items) => Column(children: [
              for (final project in items) CheckboxListTile(
                value: _projectIds.contains(project.id), title: Text(project.name),
                onChanged: _busy ? null : (v) => setState(() {
                  if (v == true) { _projectIds.add(project.id); } else { _projectIds.remove(project.id); }
                }),
              ),
            ]),
            loading: () => const Text('Loading projects…'),
            error: (_, __) => const Text('Projects unavailable. Turn off project filtering or retry.'),
          ),
          SwitchListTile.adaptive(title: const Text('Advanced: private webhook receiver'),
            value: _advanced, onChanged: _busy ? null : (v) => setState(() => _advanced = v)),
          if (_advanced && device == null) TextField(controller: _enrollment, obscureText: true, autocorrect: false,
            decoration: const InputDecoration(labelText: 'Gateway enrollment token (if required)'), enabled: !_busy),
          if (_advanced) TextField(controller: _custom,
            decoration: const InputDecoration(labelText: 'Private HTTPS webhook URL', hintText: 'https://relay.example.com/dokploy'),
            autocorrect: false, keyboardType: TextInputType.url, enabled: !_busy),
          FilledButton(onPressed: _busy || (_specificProjects && (_projectIds.isEmpty || projects?.hasValue != true)) || ![_failed,_deployed,_database,_backup,_volume,_restart,_cleanup,_threshold].any((v) => v)
            ? null : () => _run(_enable), child: const Text('Enable and test push')),
        ],
        if (sub != null) ...[
          Text(sub.installed ? 'Webhook configured • local alerts paused' : 'Paired • manual setup may be needed'),
          if (device != null && PushNotifications.instance.supportsCriticalAlerts) ...[
            const Text('Apple Critical Alerts can sound even when your iPhone is muted or Focus is on. Permission applies to selected critical events across all instances on this device.'),
            OutlinedButton(
              onPressed: _busy ? null : () => _run((id) async {
                final allowed = await PushNotifications.instance
                    .syncCriticalAlerts(request: true);
                if (!_active(id)) return;
                setState(() => _notice = allowed
                    ? 'Apple Critical Alerts authorized. Select critical events below.'
                    : 'Critical Alerts are off. Check Settings → Notifications → DployGo. Selected events remain Time Sensitive.');
              }),
              child: const Text('Allow or check Apple Critical Alerts'),
            ),
          ],
          if (!sub.installed)
            OutlinedButton(
              onPressed: _busy || gateway == null || device == null
                  ? null
                  : () => _run((id) async {
                      final installed = sub.configured(
                        sub.destination ?? sub.webhookUrl,
                        sub.channelName ?? 'DployGo ${sub.id}',
                      );
                      await _store.saveSubscription(gateway, id, installed);
                      if (_active(id)) setState(() => _sub = installed);
                    }),
              child: const Text('Confirm manual webhook and pause local alerts'),
            ),
          if (_status?['status'] is String) Text('Gateway: ${_status!['status']}'),
          if (_status?['lastEventAt'] is String) Text('Last received: ${_status!['lastEventAt']}'),
          _criticalPolicy(sub),
          const Text('For manual setup, create a Webhook notification in Dokploy, choose events, then use the receiver URL and Authorization header below. This is a scoped delivery credential, not your device management token.'),
          OutlinedButton(onPressed: _busy ? null : () => _copy(sub.destination ?? sub.webhookUrl), child: const Text('Copy webhook URL')),
          OutlinedButton(onPressed: _busy ? null : () => _copy('Bearer ${sub.deliveryToken}'), child: const Text('Copy Authorization header value')),
          if (_advanced) OutlinedButton(onPressed: _busy ? null : () => _copy(sub.pushUrl), child: const Text('Copy private relay push API URL')),
          OutlinedButton(onPressed: _busy || device == null || gateway == null ? null : () => _run((id) async {
            await gateway.test(device, sub);
            if (_active(id)) setState(() => _notice = 'Test requested. Check your device.');
          }), child: const Text('Send gateway test')),
          OutlinedButton(onPressed: _busy || device == null || gateway == null ? null : () => _run((id) async {
            final status = await gateway.status(device, sub);
            if (_active(id)) setState(() => _acceptPolicy(status));
          }), child: const Text('Refresh status')),
          TextButton(onPressed: _busy ? null : () async {
            final yes = await showDialog<bool>(context: context, builder: (context) => AlertDialog(
              title: const Text('Revoke push delivery?'),
              content: const Text('This revokes this instance’s delivery token. Remove its webhook from Dokploy separately.'),
              actions: [
                TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
                TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('Revoke')),
              ]));
            if (yes == true && mounted) await _run(_revoke);
          }, child: const Text('Disconnect push')),
        ],
        if (device != null) TextButton(
          onPressed: _busy ? null : () async {
            final yes = await showDialog<bool>(context: context,
              builder: (context) => AlertDialog(
              title: const Text('Reset all push registrations?'),
              content: const Text('This revokes delivery for every Dokploy instance on this device. You must reconnect each instance and remove old webhooks.'),
              actions: [
                TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
                TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('Reset')),
              ],
            ));
            if (yes == true && mounted) await _run(_reset);
          },
          child: const Text('Reset push device'),
        ),
        if (_notice != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(_notice!)),
      ]),
    ));
  }
}

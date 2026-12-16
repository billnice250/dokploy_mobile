import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../core/providers.dart';
import '../domain/failures.dart';
import '../domain/models.dart';

class BackupHealthScreen extends ConsumerWidget {
  const BackupHealthScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final instance = ref.watch(currentInstanceProvider);
    final health = ref.watch(backupHealthProvider);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Backup health'),
        actions: [
          IconButton(
            tooltip: 'Check backup storage',
            icon: const Icon(Icons.refresh),
            onPressed: health.isLoading
                ? null
                : () => ref.invalidate(backupHealthProvider),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(instance.name, style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 8),
          const Text(
            'Checks stored backups of Dokploy’s own database and configuration. '
            'It does not check app databases or volumes.',
          ),
          const SizedBox(height: 16),
          if (instance.demo) ...[
            const Text('Demo data. No backup storage was checked.'),
            const SizedBox(height: 12),
          ],
          if (health.isLoading)
            const LinearProgressIndicator(
                semanticsLabel: 'Checking backup storage')
          else
            health.when(
              loading: () => const SizedBox.shrink(),
              error: (error, _) => _BackupResult(
                icon: Icons.cloud_off_outlined,
                title: 'Backup status unavailable',
                body: switch (error) {
                  DokployFailure(kind: DokployFailureKind.unauthorized) ||
                  DokployFailure(kind: DokployFailureKind.forbidden) =>
                    'This connection needs Dokploy admin access to inspect control-plane backups.',
                  DokployFailure(kind: DokployFailureKind.tlsFailure) =>
                    'A trusted HTTPS connection is required to check backup storage.',
                  _ =>
                    'Dokploy could not confirm what is in storage. Check the backup destination in the Dokploy panel.',
                },
              ),
              data: (value) => _healthResult(value),
            ),
        ],
      ),
    );
  }

  Widget _healthResult(BackupHealth health) {
    switch (health.state) {
      case BackupHealthState.archiveFound:
        final archive = health.latest!;
        final time =
            DateFormat.yMMMd().add_jm().format(archive.modifiedAt.toLocal());
        final size = _formatSize(archive.sizeBytes);
        final encrypted = archive.encrypted ? ' · Encrypted archive' : '';
        return _BackupResult(
          icon: Icons.inventory_2_outlined,
          title: 'Latest archive found',
          body: 'Storage last modified: $time\n$size$encrypted\n\n'
              'This confirms an archive is present, not that it can be restored.'
              '${health.incomplete ? '\nSome backup locations could not be fully checked.' : ''}',
        );
      case BackupHealthState.noConfiguration:
        return const _BackupResult(
          icon: Icons.settings_outlined,
          title: 'No control-plane backups visible',
          body:
              'Check Web Server → Backups in the Dokploy panel to confirm a backup is configured.',
        );
      case BackupHealthState.noArchive:
        return const _BackupResult(
          icon: Icons.folder_open_outlined,
          title: 'No archive found',
          body:
              'A backup is configured, but the checked storage did not list a Dokploy archive.',
        );
      case BackupHealthState.unavailable:
        return const _BackupResult(
          icon: Icons.cloud_off_outlined,
          title: 'Backup status unavailable',
          body:
              'One or more locations could not be verified. Check the backup destination in Dokploy.',
        );
    }
  }

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    final units = ['KiB', 'MiB', 'GiB', 'TiB'];
    var amount = bytes / 1024;
    var unit = 0;
    while (amount >= 1024 && unit < units.length - 1) {
      amount /= 1024;
      unit++;
    }
    return '${amount.toStringAsFixed(1)} ${units[unit]}';
  }
}

class _BackupResult extends StatelessWidget {
  const _BackupResult({
    required this.icon,
    required this.title,
    required this.body,
  });

  final IconData icon;
  final String title;
  final String body;

  @override
  Widget build(BuildContext context) => Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon),
              const SizedBox(height: 8),
              Text(title, style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 8),
              Text(body),
            ],
          ),
        ),
      );
}

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/providers.dart';
import '../domain/models.dart';
import 'server_containers.dart';
import 'terminal.dart';

/// A root-level route, rather than pushing a second StatefulShellRoute.
class TerminalTargetsScreen extends ConsumerWidget {
  const TerminalTargetsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final servers = ref.watch(serversProvider);
    final instance = ref.watch(currentInstanceProvider);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Terminal'),
        actions: [
          IconButton(
            tooltip: 'Refresh terminal targets',
            onPressed: () => ref.invalidate(serversProvider),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: SafeArea(
        child: servers.when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (_, __) => Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    'Could not load servers. Check the connection and permissions.',
                    textAlign: TextAlign.center,
                  ),
                  TextButton(
                    onPressed: () => ref.invalidate(serversProvider),
                    child: const Text('Retry'),
                  ),
                ],
              ),
            ),
          ),
          data: (items) => ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Text(
                'Select a target',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 8),
              Text(
                'Open an SSH session or select a running container.',
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              if (!instance.demo) ...[
                const SizedBox(height: 12),
                const Card(
                  child: ListTile(
                    leading: Icon(Icons.info_outline),
                    title: Text('Dokploy 0.32 terminal permissions'),
                    subtitle: Text(
                      'Restricted API keys cannot open WebSocket shells. Use the least privilege needed; a full-access key is required for these sessions.',
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 12),
              if (items.isEmpty)
                const Card(
                  child: ListTile(
                    leading: Icon(Icons.dns_outlined),
                    title: Text('No accessible servers'),
                    subtitle: Text(
                      'Check server.read access and server assignments in Dokploy.',
                    ),
                  ),
                ),
              for (final server in items.where((item) => item.id.isNotEmpty))
                _TerminalTargetCard(server: server),
            ],
          ),
        ),
      ),
    );
  }
}

class _TerminalTargetCard extends StatelessWidget {
  const _TerminalTargetCard({required this.server});
  final ServerModel server;

  @override
  Widget build(BuildContext context) => Card(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.dns_outlined),
                title: Text(server.name),
                subtitle: Text(server.host),
              ),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.tonalIcon(
                    onPressed: () =>
                        Navigator.of(context, rootNavigator: true).push(
                      MaterialPageRoute<void>(
                        builder: (_) => TerminalScreen(
                          title: '${server.name} SSH',
                          serverId: server.id == 'dokploy-control-plane'
                              ? null
                              : server.id,
                        ),
                      ),
                    ),
                    icon: const Icon(Icons.terminal),
                    label: const Text('SSH terminal'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () =>
                        Navigator.of(context, rootNavigator: true).push(
                      MaterialPageRoute<void>(
                        builder: (_) => ServerContainersScreen(server: server),
                      ),
                    ),
                    icon: const Icon(Icons.inventory_2_outlined),
                    label: const Text('Containers'),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
}

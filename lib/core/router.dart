import 'package:go_router/go_router.dart';
import '../screens/shell.dart';
import '../screens/dashboard.dart';
import '../screens/projects.dart';
import '../screens/activity.dart';
import '../screens/servers.dart';
import '../screens/terminal_targets.dart';
import '../screens/service_detail.dart';
import '../screens/operations.dart';
import '../screens/dokploy_update.dart';
import '../screens/backup_health.dart';
import '../screens/settings.dart';
import '../screens/deployment_detail.dart';
import '../screens/notifications.dart';
import '../screens/notification_settings.dart';
import '../screens/traefik_requests.dart';
import '../screens/databases.dart';
import '../screens/widgets_screen.dart';

// Let Flutter's platform route select the initial page. Normal launches still
// start at `/`, while deep links and store-screenshot captures can open a
// specific route without a special build of the app.
final router = GoRouter(
  routes: [
    StatefulShellRoute(
      builder: (context, state, navigationShell) =>
          AppShell(navigationShell: navigationShell),
      navigatorContainerBuilder: (context, navigationShell, children) =>
          AnimatedBranchContainer(
        currentIndex: navigationShell.currentIndex,
        children: children,
      ),
      branches: [
        StatefulShellBranch(
          routes: [
            GoRoute(path: '/', builder: (c, s) => const DashboardScreen()),
          ],
        ),
        StatefulShellBranch(
          routes: [
            GoRoute(
              path: '/projects',
              builder: (c, s) => const ProjectsScreen(),
            ),
          ],
        ),
        StatefulShellBranch(
          routes: [
            GoRoute(
              path: '/activity',
              builder: (c, s) => const ActivityScreen(),
            ),
          ],
        ),
        StatefulShellBranch(
          routes: [
            GoRoute(path: '/servers', builder: (c, s) => const ServersScreen()),
          ],
        ),
      ],
    ),
    GoRoute(
      path: '/service/:id',
      builder: (c, s) =>
          ServiceDetailScreen(serviceId: s.pathParameters['id']!),
    ),
    GoRoute(
      path: '/deployment/:id',
      builder: (c, s) =>
          DeploymentDetailScreen(deploymentId: s.pathParameters['id']!),
    ),
    GoRoute(path: '/operations', builder: (c, s) => const OperationsScreen()),
    GoRoute(
      path: '/terminal-targets',
      builder: (c, s) => const TerminalTargetsScreen(),
    ),
    GoRoute(
      path: '/dokploy-updates',
      builder: (c, s) => const DokployUpdateScreen(),
    ),
    GoRoute(
      path: '/backup-health',
      builder: (c, s) => const BackupHealthScreen(),
    ),
    GoRoute(path: '/databases', builder: (c, s) => const DatabasesScreen()),
    GoRoute(path: '/widgets', builder: (c, s) => const WidgetsScreen()),
    GoRoute(
      path: '/traefik-requests',
      builder: (c, s) => const TraefikRequestsScreen(),
    ),
    GoRoute(path: '/settings', builder: (c, s) => const SettingsScreen()),
    GoRoute(
      path: '/notifications',
      builder: (c, s) => const NotificationsScreen(),
    ),
    GoRoute(
      path: '/notification-settings',
      builder: (c, s) => const NotificationSettingsScreen(),
    ),
  ],
);

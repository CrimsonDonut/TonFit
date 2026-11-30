import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../core/theme/app_colors.dart';
import '../data/repositories/session_repository.dart';

/// The frame around the two main tabs: a top bar with the app name on the left
/// and Programs and Settings on the right, and a bottom bar to switch between Home and
/// History. Full-screen flows (choose program, add exercise, settings) are
/// pushed above this and cover it.
class AppShell extends ConsumerWidget {
  const AppShell({super.key, required this.navigationShell});

  final StatefulNavigationShell navigationShell;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final text = Theme.of(context).textTheme;
    final index = navigationShell.currentIndex;

    // After an update that changes how progress is calculated, every cached
    // value is rebuilt once. Show that instead of numbers that are half old and
    // half new. (If the rebuild fails the app opens anyway and tries again at
    // the next start.)
    if (ref.watch(derivedDataProvider).isLoading) {
      return const _UpdatingScreen();
    }

    return PopScope(
      // Back from History goes Home first; back from Home leaves the app.
      canPop: index == 0,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) navigationShell.goBranch(0);
      },
      child: Scaffold(
        appBar: AppBar(
          title: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Image.asset(
                'assets/images/logo.png',
                height: 26,
                filterQuality: FilterQuality.medium,
                excludeFromSemantics: true,
                // If the asset ever fails to load, show just the name rather
                // than an error box that overflows the bar.
                errorBuilder: (context, error, stackTrace) =>
                    const SizedBox.shrink(),
              ),
              const SizedBox(width: 10),
              Text(
                'TonFit',
                style: text.headlineLarge?.copyWith(fontSize: 22),
              ),
            ],
          ),
          actions: [
            IconButton(
              icon: const Icon(Icons.book_outlined),
              tooltip: 'Programs',
              onPressed: () => context.push('/my-programs'),
            ),
            IconButton(
              icon: const Icon(Icons.settings_outlined),
              tooltip: 'Settings',
              onPressed: () => context.push('/settings'),
            ),
            const SizedBox(width: 4),
          ],
          bottom: const PreferredSize(
            preferredSize: Size.fromHeight(1),
            child: Divider(),
          ),
        ),
        body: navigationShell,
        bottomNavigationBar: DecoratedBox(
          decoration: const BoxDecoration(
            border: Border(top: BorderSide(color: AppColors.hairline)),
          ),
          child: NavigationBar(
            selectedIndex: index,
            // Tapping the tab you are already on returns to its first screen.
            onDestinationSelected: (i) =>
                navigationShell.goBranch(i, initialLocation: i == index),
            destinations: const [
              NavigationDestination(
                icon: Icon(Icons.home_outlined),
                selectedIcon: Icon(Icons.home),
                label: 'Home',
              ),
              NavigationDestination(
                icon: Icon(Icons.history),
                label: 'History',
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Shown for the moment it takes to recalculate existing workouts after an
/// update. A few seconds at most for a normal history.
class _UpdatingScreen extends StatelessWidget {
  const _UpdatingScreen();

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              const SizedBox(height: 24),
              Text('Updating your workouts', style: text.titleMedium),
              const SizedBox(height: 8),
              Text(
                'Recalculating your progress with the improved formula. '
                'This happens once after an update.',
                style: text.bodySmall,
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

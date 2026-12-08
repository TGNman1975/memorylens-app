import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'database/app_database.dart';
import 'providers/memory_provider.dart';
import 'repositories/memory_repository.dart';
import 'screens/home_screen.dart';
import 'screens/memory_detail_screen.dart';
import 'services/backup_service.dart';
import 'services/notification_service.dart';
import 'theme/app_theme.dart';

final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await NotificationService.initialize();

  NotificationService.onNotificationTap = _openMemoryFromNotification;

  final launchDetails =
      await NotificationService.getNotificationAppLaunchDetails();

  final launchedMemoryId = launchDetails?.didNotificationLaunchApp == true
      ? int.tryParse(launchDetails?.notificationResponse?.payload ?? '')
      : null;

  final database = AppDatabase();
  final repository = MemoryRepository(database);
  await _restoreBackupReminder(database);
  unawaited(_restoreMemoryReminders(database));
  unawaited(_recoverInterruptedRestore(database));

  runApp(
    ChangeNotifierProvider(
      create: (_) => MemoryProvider(repository)..loadMemories(),
      child: MemoryLensApp(initialMemoryId: launchedMemoryId),
    ),
  );
}

Future<void> _recoverInterruptedRestore(AppDatabase database) async {
  try {
    await BackupService(database).recoverInterruptedRestore();
  } catch (_) {
    // The library is usable even when cleanup has to wait until next launch.
  }
}

Future<void> _restoreBackupReminder(AppDatabase database) async {
  try {
    final state = await database.getBackupState();
    await NotificationService.syncBackupReminder(
      BackupCadence.values.byName(state.read<String>('cadence')),
    );
  } catch (_) {
    // A notification provider failure must not prevent app startup.
  }
}

Future<void> _restoreMemoryReminders(AppDatabase database) async {
  try {
    await NotificationService.syncFutureMemoryReminders(
      await database.getAllMemories(),
    );
  } catch (_) {
    // Stored reminders can be scheduled on a later launch.
  }
}

void _openMemoryFromNotification(int memoryId) {
  final context = navigatorKey.currentContext;

  if (context == null) return;

  final provider = context.read<MemoryProvider>();

  Memory? memory;

  for (final item in provider.memories) {
    if (item.id == memoryId) {
      memory = item;
      break;
    }
  }

  if (memory == null) return;

  navigatorKey.currentState?.push(
    MaterialPageRoute(builder: (_) => MemoryDetailScreen(memory: memory!)),
  );
}

class MemoryLensApp extends StatefulWidget {
  const MemoryLensApp({super.key, this.initialMemoryId});

  final int? initialMemoryId;

  @override
  State<MemoryLensApp> createState() => _MemoryLensAppState();
}

class _MemoryLensAppState extends State<MemoryLensApp> {
  bool _openedInitialMemory = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();

    if (_openedInitialMemory) return;

    final memoryId = widget.initialMemoryId;

    if (memoryId == null) {
      _openedInitialMemory = true;
      return;
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;

      _openedInitialMemory = true;
      _openMemoryFromNotification(memoryId);
    });
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: navigatorKey,
      title: 'MemoryLens',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.darkTheme,
      builder: (context, child) {
        final theme = Theme.of(context);
        final titleSize =
            theme.appBarTheme.titleTextStyle?.fontSize ??
            theme.textTheme.titleLarge?.fontSize ??
            22;
        final height =
            MediaQuery.textScalerOf(context).scale(titleSize) * 1.3 + 16;
        return Theme(
          data: theme.copyWith(
            appBarTheme: theme.appBarTheme.copyWith(
              toolbarHeight: height.clamp(kToolbarHeight, double.infinity),
            ),
          ),
          child: child!,
        );
      },
      home: const HomeScreen(),
    );
  }
}

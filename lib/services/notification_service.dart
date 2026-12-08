import 'dart:io';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:timezone/data/latest.dart' as tz;
import 'package:timezone/timezone.dart' as tz;

import '../database/app_database.dart';
import 'backup_service.dart';

class NotificationService {
  static final FlutterLocalNotificationsPlugin _notifications =
      FlutterLocalNotificationsPlugin();

  static const String _channelId = 'memory_reminders';
  static const String _channelName = 'Memory Reminders';
  static const String _channelDescription =
      'Reminders for saved MemoryLens memories.';

  static void Function(int memoryId)? onNotificationTap;
  static const _backupReminderId = -1;

  static Future<bool> notificationsAllowed({bool request = false}) async {
    final android = _notifications
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    if (Platform.isAndroid) {
      if (request) await android?.requestNotificationsPermission();
      return await android?.areNotificationsEnabled() ?? false;
    }
    if (Platform.isIOS) {
      final ios = _notifications
          .resolvePlatformSpecificImplementation<
            IOSFlutterLocalNotificationsPlugin
          >();
      if (request) await ios?.requestPermissions(alert: true, sound: true);
      final status = await ios?.checkPermissions();
      return status?.isAlertEnabled == true ||
          status?.isProvisionalEnabled == true;
    }
    return false;
  }

  static Future<bool> syncBackupReminder(
    BackupCadence cadence, {
    bool request = false,
    bool reset = false,
  }) async {
    if (!Platform.isIOS && !Platform.isAndroid) return false;
    if (cadence == BackupCadence.off) {
      await _notifications.cancel(id: _backupReminderId);
      return false;
    }
    if (!await notificationsAllowed(request: request)) return false;
    final payload = 'backup-${cadence.name}';
    final pending = await _notifications.pendingNotificationRequests();
    if (!reset &&
        pending.any(
          (item) => item.id == _backupReminderId && item.payload == payload,
        )) {
      return true;
    }
    await _notifications.cancel(id: _backupReminderId);
    final days = switch (cadence) {
      BackupCadence.weekly => 7,
      BackupCadence.fortnightly => 14,
      BackupCadence.monthly => 30,
      BackupCadence.off => throw StateError('Backup reminders are off.'),
    };
    await _notifications.periodicallyShowWithDuration(
      id: _backupReminderId,
      title: 'Back up your MemoryLens memories',
      body: 'Open Backup & Restore in Settings to save an encrypted copy.',
      repeatDurationInterval: Duration(days: days),
      notificationDetails: const NotificationDetails(
        android: AndroidNotificationDetails(
          'backup_reminders',
          'Backup reminders',
        ),
        iOS: DarwinNotificationDetails(),
      ),
      androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
      payload: payload,
    );
    return true;
  }

  static Future<void> syncFutureMemoryReminders(List<Memory> memories) async {
    if (!await notificationsAllowed()) return;
    final pending = {
      for (final request in await _notifications.pendingNotificationRequests())
        request.id,
    };
    final now = DateTime.now();
    final future =
        memories
            .where(
              (memory) =>
                  memory.reminderAt?.isAfter(now) == true &&
                  !pending.contains(memory.id),
            )
            .toList()
          ..sort((a, b) => a.reminderAt!.compareTo(b.reminderAt!));
    for (final memory in future) {
      // iOS keeps a finite number of scheduled notifications.
      if (Platform.isIOS && pending.length >= 64) break;
      await scheduleReminder(
        memoryId: memory.id,
        title: memory.title,
        reminderAt: memory.reminderAt!,
        requestPermissions: false,
      );
      pending.add(memory.id);
    }
  }

  static Future<void> initialize() async {
    tz.initializeTimeZones();

    final timezoneInfo = await FlutterTimezone.getLocalTimezone();

    final identifier = timezoneInfo.identifier;
    final location = identifier == 'GMT'
        ? tz.UTC
        : tz.timeZoneDatabase.locations[identifier] ?? tz.UTC;
    tz.setLocalLocation(location);

    const androidSettings = AndroidInitializationSettings(
      '@mipmap/ic_launcher',
    );

    const iosSettings = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    );

    final settings = InitializationSettings(
      android: androidSettings,
      iOS: iosSettings,
    );

    await _notifications.initialize(
      settings: settings,
      onDidReceiveNotificationResponse: _onNotificationTapped,
    );

    await _createAndroidChannel();

    // IMPORTANT:
    // Do not request notification/alarm permissions here.
    //
    // Permissions are requested only when the user actually
    // creates a reminder.
  }

  static Future<void> _createAndroidChannel() async {
    const channel = AndroidNotificationChannel(
      _channelId,
      _channelName,
      description: _channelDescription,
      importance: Importance.high,
    );

    await _notifications
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >()
        ?.createNotificationChannel(channel);
  }

  static Future<void> _requestPermissions() async {
    final android = _notifications
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();

    // Notification permission is requested when the user
    // actually chooses to create a reminder.
    await android?.requestNotificationsPermission();

    // Exact alarm permission is also requested only when
    // the user actually chooses to create a reminder.
    await android?.requestExactAlarmsPermission();

    final ios = _notifications
        .resolvePlatformSpecificImplementation<
          IOSFlutterLocalNotificationsPlugin
        >();

    await ios?.requestPermissions(alert: true, badge: true, sound: true);
  }

  static Future<NotificationAppLaunchDetails?>
  getNotificationAppLaunchDetails() {
    return _notifications.getNotificationAppLaunchDetails();
  }

  static Future<void> scheduleReminder({
    required int memoryId,
    required String title,
    required DateTime reminderAt,
    bool requestPermissions = true,
  }) async {
    if (reminderAt.isBefore(DateTime.now())) {
      return;
    }

    // Ask for permissions at the moment the user actually
    // saves a reminder.
    if (requestPermissions) await _requestPermissions();

    await cancelReminder(memoryId);

    final scheduledDate = tz.TZDateTime.from(reminderAt, tz.local);

    await _notifications.zonedSchedule(
      id: memoryId,
      title: 'MemoryLens Reminder',
      body: title,
      scheduledDate: scheduledDate,
      notificationDetails: const NotificationDetails(
        android: AndroidNotificationDetails(
          _channelId,
          _channelName,
          channelDescription: _channelDescription,
          importance: Importance.high,
          priority: Priority.high,
        ),
        iOS: DarwinNotificationDetails(
          presentAlert: true,
          presentBadge: true,
          presentSound: true,
        ),
      ),
      androidScheduleMode: requestPermissions
          ? AndroidScheduleMode.exactAllowWhileIdle
          : AndroidScheduleMode.inexactAllowWhileIdle,
      payload: memoryId.toString(),
    );
  }

  static Future<void> cancelReminder(int memoryId) async {
    await _notifications.cancel(id: memoryId);
  }

  static void _onNotificationTapped(NotificationResponse response) {
    final payload = response.payload;

    if (payload == null) return;

    final memoryId = int.tryParse(payload);

    if (memoryId == null) return;

    onNotificationTap?.call(memoryId);
  }
}

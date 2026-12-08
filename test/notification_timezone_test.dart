import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memory_lens/services/notification_service.dart';
import 'package:timezone/timezone.dart' as tz;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  IOSFlutterLocalNotificationsPlugin.registerWith();
  const timezone = MethodChannel('flutter_timezone');
  const notifications = MethodChannel(
    'dexterous.com/flutter/local_notifications',
  );
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    messenger.setMockMethodCallHandler(notifications, (_) async => true);
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(timezone, null);
    messenger.setMockMethodCallHandler(notifications, null);
    tz.setLocalLocation(tz.UTC);
  });

  for (final (identifier, expected) in [
    ('GMT', 'Etc/UTC'),
    ('Australia/Perth', 'Australia/Perth'),
    ('Unknown/TimeZone', 'Etc/UTC'),
  ]) {
    test('initializes notifications when iOS returns $identifier', () async {
      messenger.setMockMethodCallHandler(timezone, (_) async => identifier);

      await NotificationService.initialize();

      expect(tz.local.name, expected);
    });
  }
}

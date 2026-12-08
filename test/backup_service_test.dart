import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memory_lens/database/app_database.dart';
import 'package:memory_lens/providers/memory_provider.dart';
import 'package:memory_lens/repositories/memory_repository.dart';
import 'package:memory_lens/screens/backup_screen.dart';
import 'package:memory_lens/services/backup_service.dart';
import 'package:memory_lens/services/image_storage_service.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

void main() {
  const password = 'a unique long backup passphrase';
  final note = List.filled(2000, 'A long memory about Australia ☀️\n').join();
  final createdAt = DateTime.utc(2024, 3, 4, 5, 6, 7);
  final updatedAt = DateTime.utc(2025, 4, 3, 2, 1);
  final reminderAt = DateTime.utc(2040, 10, 12, 5);
  const photoBytes = [11, 22, 33, 44];
  late Directory root;
  late File archive;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('memorylens-backup-test-');
    final documents = await Directory(p.join(root.path, 'source')).create();
    final photos = await Directory(
      p.join(documents.path, 'memory_photos'),
    ).create();
    await File(p.join(photos.path, 'original.jpg')).writeAsBytes(photoBytes);
    final source = AppDatabase.forTesting(NativeDatabase.memory());
    final folder = await source.saveFolder('Road trip');
    await source.setBackupCadence('fortnightly');
    for (var copy = 0; copy < 2; copy++) {
      await source.addMemory(
        MemoriesCompanion.insert(
          title: 'A photographed memory',
          note: Value(note),
          imagePath: const Value(
            '/old/container/Documents/memory_photos/original.jpg',
          ),
          latitude: const Value(-31.95),
          longitude: const Value(115.86),
          favourite: const Value(true),
          createdAt: Value(createdAt),
          updatedAt: Value(updatedAt),
          reminderAt: Value(reminderAt),
          folderId: Value(folder),
        ),
      );
    }
    await source.addMemory(
      MemoriesCompanion.insert(
        title: 'Plain note',
        createdAt: Value(createdAt),
      ),
    );
    archive = File(p.join(root.path, 'test.mlbackup'));
    final backup = BackupService(source, documents: () async => documents);
    final revision = await backup.exportTo(archive, password);
    // Creating the encrypted file alone never marks an export as successful.
    expect(
      (await source.getBackupState()).readNullable<int>('exported_at'),
      isNull,
    );
    await source.recordBackupExport(revision, 1700000000000);
    await source.close();
  });

  tearDownAll(() async {
    await root.delete(recursive: true);
  });

  Future<(AppDatabase, Directory, BackupService)> destination() async {
    final documents = await root.createTemp('destination-');
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    return (
      db,
      documents,
      BackupService(
        db,
        documents: () async => documents,
        cache: () async => root,
      ),
    );
  }

  test(
    'transfers all fields and photo bytes, keeps distinct identical rows, and skips repeats',
    () async {
      final (db, documents, backup) = await destination();
      final restored = await backup.restoreFrom(archive, password);
      expect(restored, hasLength(3));
      final photos = restored
          .where((memory) => memory.imagePath != null)
          .toList();
      expect(photos, hasLength(2));
      expect(photos.first.id, isNot(photos.last.id));
      for (final memory in photos) {
        expect(memory.title, 'A photographed memory');
        expect(memory.note, note);
        expect(memory.latitude, -31.95);
        expect(memory.longitude, 115.86);
        expect(memory.favourite, isTrue);
        expect(memory.createdAt.isAtSameMomentAs(createdAt), isTrue);
        expect(memory.updatedAt!.isAtSameMomentAs(updatedAt), isTrue);
        expect(memory.reminderAt!.isAtSameMomentAs(reminderAt), isTrue);
        expect(
          memory.folderId,
          (await db.getFolders()).singleWhere((f) => f.name == 'Road trip').id,
        );
        expect(p.isAbsolute(memory.imagePath!), isFalse);
        final photo = await ImageStorageService.resolveImageFile(
          memory.imagePath,
          documents: documents,
        );
        expect(await photo!.readAsBytes(), photoBytes);
      }
      expect(
        (await db.getBackupState()).read<String>('cadence'),
        'fortnightly',
      );
      expect(
        (await db.getBackupState()).readNullable<int>('exported_at'),
        isNull,
      );
      expect(await backup.restoreFrom(archive, password), isEmpty);
      expect(await db.getAllMemories(), hasLength(3));
      await db.updateMemory(
        photos.first.copyWith(title: 'Edited on the new phone'),
      );
      expect(await backup.restoreFrom(archive, password), hasLength(1));
      expect(
        (await db.getMemory(photos.first.id))?.title,
        'Edited on the new phone',
      );
      final bytes = await archive.readAsBytes();
      expect(latin1.decode(bytes), isNot(contains('A photographed memory')));
    },
  );

  test(
    'rejects wrong password, corruption and unsupported version before any changes',
    () async {
      final (db, documents, backup) = await destination();
      await db.addMemory(MemoriesCompanion.insert(title: 'Already here'));
      await expectLater(
        backup.restoreFrom(archive, 'wrong backup passphrase'),
        throwsA(isA<BackupException>()),
      );
      final bytes = await archive.readAsBytes();
      final damaged = File(p.join(root.path, 'damaged.mlbackup'));
      bytes[bytes.length - 1] ^= 1;
      await damaged.writeAsBytes(bytes);
      await expectLater(
        backup.restoreFrom(damaged, password),
        throwsA(isA<BackupException>()),
      );
      bytes[5] = 2;
      await damaged.writeAsBytes(bytes);
      await expectLater(
        backup.restoreFrom(damaged, password),
        throwsA(isA<BackupException>()),
      );
      expect((await db.getAllMemories()).single.title, 'Already here');
      expect(await documents.list().toList(), isEmpty);
    },
  );

  test(
    'rejects authenticated paths and oversized files before creating directories',
    () async {
      final (db, documents, backup) = await destination();
      final hostile = File(p.join(root.path, 'invalid-path.mlbackup'));
      const header = [77, 76, 69, 78, 83, 1];
      final salt = List.filled(16, 9);
      final key = await Pbkdf2(
        macAlgorithm: Hmac.sha256(),
        iterations: 600000,
        bits: 256,
      ).deriveKeyFromPassword(password: password, nonce: salt);
      final box = await AesGcm.with256bits().encrypt(
        utf8.encode(
          '{"folders":[],"memories":[],"cadence":"weekly","photos":["../escape"]}',
        ),
        secretKey: key,
        aad: [...header, 0, 0, 0, 0],
      );
      final length = ByteData(4)..setUint32(0, box.cipherText.length);
      await hostile.writeAsBytes([
        ...header,
        ...salt,
        ...length.buffer.asUint8List(),
        ...box.concatenation(),
      ]);
      await expectLater(
        backup.restoreFrom(hostile, password),
        throwsA(isA<BackupException>()),
      );
      final handle = await hostile.open(mode: FileMode.write);
      await handle.truncate(BackupService.maxFileBytes + 1);
      await handle.close();
      await expectLater(
        backup.restoreFrom(hostile, password),
        throwsA(isA<BackupException>()),
      );
      expect(await db.getAllMemories(), isEmpty);
      expect(await documents.list().toList(), isEmpty);
    },
  );

  test(
    'interrupted merge rolls back records, folders and promoted photos and can be retried',
    () async {
      final (db, documents, backup) = await destination();
      final existing = await db.addMemory(
        MemoriesCompanion.insert(title: 'Keep me'),
      );
      await db.setBackupCadence('monthly');
      final before = (await db.getBackupState()).read<int>('revision');
      await db.customStatement('''
      CREATE TRIGGER interrupt_restore BEFORE INSERT ON memories
      WHEN NEW.title = 'A photographed memory'
        AND EXISTS (SELECT 1 FROM memories WHERE title = NEW.title)
      BEGIN SELECT RAISE(ABORT, 'simulated write failure'); END
    ''');
      await expectLater(backup.restoreFrom(archive, password), throwsException);
      expect((await db.getAllMemories()).single.id, existing);
      expect(
        (await db.getFolders()).any((f) => f.name == 'Road trip'),
        isFalse,
      );
      expect((await db.getBackupState()).read<int>('revision'), before);
      expect(
        await Directory(
          p.join(documents.path, 'memory_photos'),
        ).list().toList(),
        isEmpty,
      );
      await db.customStatement('DROP TRIGGER interrupt_restore');
      expect(await backup.restoreFrom(archive, password), hasLength(3));
      expect(await db.getAllMemories(), hasLength(4));
      expect((await db.getMemory(existing))!.title, 'Keep me');
      expect((await db.getBackupState()).read<String>('cadence'), 'monthly');
      final orphan = File(
        p.join(documents.path, 'memory_photos', 'backup-${'f' * 64}'),
      );
      await orphan.writeAsBytes(photoBytes);
      await backup.recoverInterruptedRestore();
      expect(await orphan.exists(), isFalse);
      final restoredPhoto = (await db.getAllMemories()).firstWhere(
        (row) => row.imagePath != null,
      );
      expect(
        await File(p.join(documents.path, restoredPhoto.imagePath!)).exists(),
        isTrue,
      );
    },
  );

  test(
    'missing photos fail export without creating a partial archive',
    () async {
      final (db, documents, backup) = await destination();
      await db.addMemory(
        MemoriesCompanion.insert(
          title: 'Missing photo',
          imagePath: const Value('memory_photos/missing.jpg'),
        ),
      );
      final file = File(p.join(documents.path, 'missing.mlbackup'));
      await expectLater(
        backup.exportTo(file, password),
        throwsA(isA<BackupException>()),
      );
      expect(await file.exists(), isFalse);
      expect(
        (await db.getBackupState()).readNullable<int>('exported_at'),
        isNull,
      );
    },
  );

  test(
    'migrates a version 3 library and tracks changes during an export',
    () async {
      final file = File(p.join(root.path, 'v3.sqlite'));
      final old = AppDatabase.forTesting(NativeDatabase(file));
      final id = await old.addMemory(
        MemoriesCompanion.insert(title: 'Prior beta memory'),
      );
      final folder = await old.saveFolder('Existing folder');
      await old.updateMemory(
        (await old.getMemory(id))!.copyWith(folderId: Value(folder)),
      );
      for (final table in ['folders', 'memories']) {
        for (final action in ['insert', 'update', 'delete']) {
          await old.customStatement('DROP TRIGGER backup_${table}_$action');
        }
      }
      await old.customStatement('DROP TABLE backup_state');
      await old.customStatement('PRAGMA user_version = 3');
      await old.close();

      final db = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(db.close);
      final before = await db.getBackupState();
      expect(before.read<String>('cadence'), 'weekly');
      expect((await db.getMemory(id))!.folderId, folder);
      final snapshot = before.read<int>('revision');
      await db.deleteFolder(folder);
      await db.recordBackupExport(snapshot, 1700000000000);
      final after = await db.getBackupState();
      expect(after.read<int>('exported_revision'), snapshot);
      expect(after.read<int>('revision'), greaterThan(snapshot));
      expect((await db.getMemory(id))!.folderId, isNull);
    },
  );

  testWidgets('backup status and controls fit large text on a narrow screen', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 650);
    tester.platformDispatcher.textScaleFactorTestValue = 3.1;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    await tester.runAsync(db.getBackupState);
    final provider = MemoryProvider(MemoryRepository(db));
    addTearDown(provider.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: provider,
        child: const MaterialApp(home: BackupScreen()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Backup & Restore'), findsOneWidget);
    await tester.drag(find.byType(ListView), const Offset(0, -500));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}

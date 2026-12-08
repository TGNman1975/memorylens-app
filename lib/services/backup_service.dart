import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' show Value;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../database/app_database.dart';
import 'image_storage_service.dart';

part 'backup_archive_file.dart';

enum BackupCadence { weekly, fortnightly, monthly, off }

class BackupException implements Exception {
  const BackupException(this.message);

  final String message;
}

class BackupService {
  BackupService(
    this.database, {
    Future<Directory> Function()? documents,
    Future<Directory> Function()? cache,
  }) : _documents = documents ?? getApplicationDocumentsDirectory,
       _cache = cache ?? getTemporaryDirectory;

  final AppDatabase database;
  final Future<Directory> Function() _documents;
  final Future<Directory> Function() _cache;

  static const maxFileBytes = 1024 * 1024 * 1024;
  static const _maxPhotoBytes = 32 * 1024 * 1024;
  static const _maxManifestBytes = 24 * 1024 * 1024;
  static const _maxRecords = 50000;

  Future<int> exportTo(File file, String password) async {
    _validatePassword(password);
    final documents = await _documents();
    return database.transaction(() async {
      final state = await database.getBackupState();
      final photos = <String, File>{};
      final paths = <String, String>{};
      final memories = <List<Object?>>[];
      final folders = await database.getFolders();
      final rows = await database.getAllMemories();
      if (rows.length > _maxRecords || folders.length > _maxRecords) {
        throw const BackupException(
          'There are too many records for one backup.',
        );
      }
      for (final memory in rows) {
        final path = memory.imagePath;
        String? key;
        if (path != null && path.isNotEmpty) {
          key = paths[path];
          if (key == null) {
            final photo = await ImageStorageService.resolveImageFile(
              path,
              documents: documents,
            );
            if (photo == null) {
              throw const BackupException(
                'A saved photo is missing. No backup was exported.',
              );
            }
            key = await _photoDigest(photo.path);
            photos.putIfAbsent(key, () => photo);
            paths[path] = key;
          }
        }
        memories.add(_record(memory, key));
      }
      final manifest = {
        'folders': [
          for (final folder in folders) [folder.id, folder.name],
        ],
        'memories': memories,
        'photos': photos.keys.toList(),
        'cadence': state.read<String>('cadence'),
      };
      final photoPaths = photos.map(
        (digest, photo) => MapEntry(digest, photo.path),
      );
      final target = file.path;
      await _writeSnapshot(target, password, manifest, photoPaths);
      return state.read<int>('revision');
    });
  }

  static Future<void> _writeSnapshot(
    String path,
    String password,
    Map<String, Object> manifest,
    Map<String, String> photos,
  ) => Isolate.run(
    () => _BackupArchiveFile.write(path, password, manifest, photos),
  );

  static Future<String> _photoDigest(String path) => Isolate.run(() async {
    final bytes = await _BackupArchiveFile.readPhoto(File(path));
    return sha256.convert(bytes).toString();
  });

  Future<List<Memory>> restoreFrom(File file, String password) async {
    _validatePassword(password);
    final documents = await _documents();
    final cache = await _cache();
    final staging = await cache.createTemp('memorylens-restore-');
    final created = <File>[];
    try {
      final archive = await _stageSnapshot(file.path, password, staging.path);
      final photos = Directory(p.join(documents.path, 'memory_photos'));
      await photos.create(recursive: true);
      return await database.transaction(
        () => _merge(archive, documents, staging, created),
      );
    } catch (_) {
      if (created.isNotEmpty) {
        try {
          await _removeOrphanedPhotos(created);
        } catch (_) {
          // A later launch can retry cleanup after a database failure.
        }
      }
      rethrow;
    } finally {
      try {
        await staging.delete(recursive: true);
      } on FileSystemException {
        // Staged files cannot be referenced by any memory.
      }
    }
  }

  static Future<_BackupArchive> _stageSnapshot(
    String path,
    String password,
    String staging,
  ) => Isolate.run(() => _BackupArchiveFile.stage(path, password, staging));

  /// A terminated process may leave promoted files after SQLite rolls back.
  Future<void> recoverInterruptedRestore() async {
    final documents = await _documents();
    final directory = Directory(p.join(documents.path, 'memory_photos'));
    if (!await directory.exists()) return;
    final managedName = RegExp(r'^backup-[a-f0-9]{64}$');
    final candidates = <File>[];
    await for (final entry in directory.list(followLinks: false)) {
      if (entry is File && managedName.hasMatch(p.basename(entry.path))) {
        candidates.add(entry);
      }
    }
    if (candidates.isNotEmpty) await _removeOrphanedPhotos(candidates);
  }

  Future<void> _removeOrphanedPhotos(List<File> files) => database.transaction(
    () async {
      final referenced = {
        for (final memory in await database.getAllMemories()) memory.imagePath,
      };
      for (final file in files) {
        if (referenced.contains('memory_photos/${p.basename(file.path)}')) {
          continue;
        }
        try {
          await file.delete();
        } on FileSystemException {
          // An unreferenced file cannot affect a memory and can be reused.
        }
      }
    },
  );

  Future<List<Memory>> _merge(
    _BackupArchive archive,
    Directory documents,
    Directory staging,
    List<File> created,
  ) async {
    final existing = await database.getAllMemories();
    final existingFolders = {
      for (final folder in await database.getFolders())
        folder.nameKey: folder.id,
    };
    final folders = <int, int>{};
    for (final entry in archive.folders.entries) {
      folders[entry.key] = existingFolders[entry.value.toLowerCase()] ??=
          await database.saveFolder(entry.value);
    }
    final counts = <String, int>{};
    final photoKeys = <String, String?>{};
    for (final row in existing) {
      final path = row.imagePath;
      if (path != null && !photoKeys.containsKey(path)) {
        final file = await ImageStorageService.resolveImageFile(
          path,
          documents: documents,
        );
        photoKeys[path] = file == null
            ? null
            : (await sha256.bind(file.openRead()).first).toString();
      }
      final signature = jsonEncode(_record(row, photoKeys[path]));
      counts.update(signature, (count) => count + 1, ifAbsent: () => 1);
    }

    final inserted = <Memory>[];
    final promoted = <String>{};
    for (final record in archive.memories) {
      final folderId = folders[record[9]];
      final signature = jsonEncode([...record.take(9), folderId]);
      final count = counts[signature] ?? 0;
      if (count > 0) {
        counts[signature] = count - 1;
        continue;
      }
      final photoKey = record[2] as String?;
      String? imagePath;
      if (photoKey != null) {
        imagePath = 'memory_photos/backup-$photoKey';
        if (promoted.add(photoKey)) {
          final destination = File(p.join(documents.path, imagePath));
          if (await destination.exists()) {
            final hash = await sha256.bind(destination.openRead()).first;
            if (hash.toString() != photoKey) {
              throw const BackupException(
                'A local photo conflicts with this backup.',
              );
            }
          } else {
            created.add(
              await File(
                p.join(staging.path, photoKey),
              ).rename(destination.path),
            );
          }
        }
      }
      final id = await database.addMemory(
        MemoriesCompanion.insert(
          title: record[0] as String,
          note: Value(record[1] as String?),
          imagePath: Value(imagePath),
          latitude: Value(record[3] as double?),
          longitude: Value(record[4] as double?),
          favourite: Value(record[5] as bool),
          createdAt: Value(_date(record[6])!),
          updatedAt: Value(_date(record[7])),
          reminderAt: Value(_date(record[8])),
          folderId: Value(folderId),
        ),
      );
      inserted.add((await database.getMemory(id))!);
    }
    if (existing.isEmpty) {
      await database.setBackupCadence(archive.cadence.name);
    }
    return inserted;
  }

  // The field order is part of archive version 1.
  static List<Object?> _record(Memory memory, String? photo) => [
    memory.title,
    memory.note,
    photo ?? (memory.imagePath?.isNotEmpty == true ? '' : null),
    memory.latitude,
    memory.longitude,
    memory.favourite,
    memory.createdAt.millisecondsSinceEpoch,
    memory.updatedAt?.millisecondsSinceEpoch,
    memory.reminderAt?.millisecondsSinceEpoch,
    memory.folderId,
  ];

  static DateTime? _date(Object? value) =>
      value == null ? null : DateTime.fromMillisecondsSinceEpoch(value as int);

  static _BackupArchive _validateArchive(Object? value) {
    Never invalid() =>
        throw const BackupException('The backup contents are invalid.');
    if (value is! Map<String, dynamic>) invalid();
    final rawFolders = value['folders'];
    final rawPhotos = value['photos'];
    final rawMemories = value['memories'];
    final cadence = BackupCadence.values.asNameMap()[value['cadence']];
    if (rawFolders is! List<dynamic> ||
        rawPhotos is! List<dynamic> ||
        rawMemories is! List<dynamic> ||
        rawFolders.length > _maxRecords ||
        rawPhotos.length > _maxRecords ||
        rawMemories.length > _maxRecords ||
        cadence == null) {
      invalid();
    }
    final folders = <int, String>{};
    final folderKeys = <String>{'all memories', 'unfiled'};
    for (final entry in rawFolders) {
      if (entry is! List<dynamic> || entry.length != 2) invalid();
      final id = entry[0];
      final name = entry[1];
      if (id is! int ||
          id <= 0 ||
          folders.containsKey(id) ||
          name is! String ||
          name.isEmpty ||
          name.trim() != name ||
          !folderKeys.add(name.toLowerCase())) {
        invalid();
      }
      folders[id] = name;
    }
    final photos = <String>{};
    final photoKey = RegExp(r'^[a-f0-9]{64}$');
    for (final key in rawPhotos) {
      if (key is! String ||
          key.length != 64 ||
          !photoKey.hasMatch(key) ||
          !photos.add(key)) {
        invalid();
      }
    }
    bool validDate(Object? value) =>
        value is int && value.abs() <= 8640000000000000 && value % 1000 == 0;
    bool validCoordinate(Object? value) =>
        value == null || (value is num && value.isFinite);
    final memories = <List<Object?>>[];
    for (final record in rawMemories) {
      if (record is! List<dynamic> ||
          record.length != 10 ||
          record[0] is! String ||
          (record[1] != null && record[1] is! String) ||
          (record[2] != null && !photos.contains(record[2])) ||
          !validCoordinate(record[3]) ||
          !validCoordinate(record[4]) ||
          record[5] is! bool ||
          !validDate(record[6]) ||
          (record[7] != null && !validDate(record[7])) ||
          (record[8] != null && !validDate(record[8])) ||
          (record[9] != null &&
              (record[9] is! int || !folders.containsKey(record[9])))) {
        invalid();
      }
      record[3] = (record[3] as num?)?.toDouble();
      record[4] = (record[4] as num?)?.toDouble();
      memories.add(record);
    }
    return _BackupArchive(folders, memories, photos, cadence);
  }

  static void _validatePassword(String password) {
    if (password.runes.length < 12 || utf8.encode(password).length > 1024) {
      throw const BackupException(
        'Use a password of at least 12 characters and at most 1,024 bytes.',
      );
    }
  }
}

class _BackupArchive {
  const _BackupArchive(this.folders, this.memories, this.photos, this.cadence);

  final Map<int, String> folders;
  final List<List<Object?>> memories;
  final Set<String> photos;
  final BackupCadence cadence;
}

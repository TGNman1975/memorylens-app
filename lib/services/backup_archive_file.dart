part of 'backup_service.dart';

/// Version 1 is an encrypted JSON manifest followed by one authenticated
/// frame per unique photo. The manifest lists photos in frame order.
class _BackupArchiveFile {
  static const _header = [77, 76, 69, 78, 83, 1]; // MLENS, version 1
  static const _saltLength = 16;
  static const _nonceLength = 12;
  static const _tagLength = 16;
  static const _frameOverhead = 4 + _nonceLength + _tagLength;
  static final _cipher = AesGcm.with256bits();

  static Future<void> write(
    String path,
    String password,
    Map<String, Object> manifest,
    Map<String, String> photos,
  ) async {
    final metadata = utf8.encode(jsonEncode(manifest));
    if (metadata.length > BackupService._maxManifestBytes) {
      throw const BackupException(
        'The notes and folders exceed the backup metadata limit.',
      );
    }

    final random = Random.secure();
    final salt = List.generate(_saltLength, (_) => random.nextInt(256));
    final key = await _deriveKey(password, salt);
    try {
      final output = await File(path).open(mode: FileMode.write);
      try {
        await output.writeFrom([..._header, ...salt]);
        await _writeFrame(output, key, 0, metadata);
        var index = 1;
        for (final entry in photos.entries) {
          final photo = await readPhoto(File(entry.value));
          if (sha256.convert(photo).toString() != entry.key) {
            throw const BackupException(
              'A saved photo changed during the backup. Try again.',
            );
          }
          await _writeFrame(output, key, index++, photo);
        }
        await output.flush();
      } finally {
        await output.close();
      }
    } finally {
      key.destroy();
    }
  }

  static Future<_BackupArchive> stage(
    String path,
    String password,
    String staging,
  ) async {
    final input = await File(path).open();
    try {
      final size = await input.length();
      if (size > BackupService.maxFileBytes) {
        throw const BackupException('The backup exceeds the 1 GiB file limit.');
      }
      final header = await input.read(_header.length);
      if (header.length != _header.length ||
          !_header
              .take(5)
              .indexed
              .every((byte) => header[byte.$1] == byte.$2)) {
        throw const BackupException('This file is not a MemoryLens backup.');
      }
      if (header.last != _header.last) {
        throw const BackupException('This backup version is not supported.');
      }
      final key = await _deriveKey(
        password,
        await _readExact(input, _saltLength),
      );
      try {
        final metadata = await _readFrame(
          input,
          key,
          0,
          BackupService._maxManifestBytes,
          size,
        );
        final archive = BackupService._validateArchive(
          jsonDecode(utf8.decode(metadata)),
        );
        var index = 1;
        for (final digest in archive.photos) {
          final photo = await _readFrame(
            input,
            key,
            index++,
            BackupService._maxPhotoBytes,
            size,
          );
          if (sha256.convert(photo).toString() != digest) {
            throw const BackupException('A photo in the backup is damaged.');
          }
          // The authenticated manifest has already validated every filename.
          await File(p.join(staging, digest)).writeAsBytes(photo, flush: true);
        }
        if (await input.position() != size || await input.readByte() != -1) {
          throw const BackupException('The backup contains unexpected data.');
        }
        return archive;
      } on SecretBoxAuthenticationError {
        throw const BackupException(
          'The password is wrong or the backup is damaged.',
        );
      } on FormatException {
        throw const BackupException('The backup contents are invalid.');
      } finally {
        key.destroy();
      }
    } finally {
      await input.close();
    }
  }

  static Future<void> _writeFrame(
    RandomAccessFile output,
    SecretKey key,
    int index,
    List<int> clear,
  ) async {
    if (await output.position() + _frameOverhead + clear.length >
        BackupService.maxFileBytes) {
      throw const BackupException(
        'This library exceeds the 1 GiB backup file limit.',
      );
    }
    final size = ByteData(4)..setUint32(0, clear.length);
    final box = await _cipher.encrypt(clear, secretKey: key, aad: _aad(index));
    await output.writeFrom(size.buffer.asUint8List());
    await output.writeFrom(box.nonce);
    await output.writeFrom(box.cipherText);
    await output.writeFrom(box.mac.bytes);
  }

  static Future<List<int>> _readFrame(
    RandomAccessFile input,
    SecretKey key,
    int index,
    int limit,
    int fileSize,
  ) async {
    final length = ByteData.sublistView(
      await _readExact(input, 4),
    ).getUint32(0);
    final encryptedLength = _nonceLength + length + _tagLength;
    if (length > limit || await input.position() + encryptedLength > fileSize) {
      throw const BackupException('The backup contains an invalid frame size.');
    }
    return _cipher.decrypt(
      SecretBox.fromConcatenation(
        await _readExact(input, encryptedLength),
        nonceLength: _nonceLength,
        macLength: _tagLength,
        copy: false,
      ),
      secretKey: key,
      aad: _aad(index),
    );
  }

  static List<int> _aad(int index) {
    final frame = ByteData(4)..setUint32(0, index);
    return [..._header, ...frame.buffer.asUint8List()];
  }

  static Future<Uint8List> _readExact(
    RandomAccessFile handle,
    int length,
  ) async {
    final bytes = await handle.read(length);
    if (bytes.length != length) {
      throw const BackupException('The backup file is incomplete.');
    }
    return bytes;
  }

  static Future<Uint8List> readPhoto(File file) async {
    final handle = await file.open();
    try {
      final size = await handle.length();
      if (size > BackupService._maxPhotoBytes) {
        throw const BackupException(
          'A saved photo exceeds the 32 MiB photo limit.',
        );
      }
      final bytes = await handle.read(size);
      if (bytes.length != size || await handle.readByte() != -1) {
        throw const BackupException(
          'A saved photo changed during the backup. Try again.',
        );
      }
      return bytes;
    } finally {
      await handle.close();
    }
  }

  static Future<SecretKey> _deriveKey(String password, List<int> salt) =>
      Pbkdf2(
        macAlgorithm: Hmac.sha256(),
        iterations: 600000,
        bits: 256,
      ).deriveKeyFromPassword(password: password, nonce: salt);
}

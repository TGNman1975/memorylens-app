import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';

import '../providers/memory_provider.dart';
import '../services/backup_service.dart';
import '../services/notification_service.dart';

class BackupScreen extends StatefulWidget {
  const BackupScreen({super.key});

  @override
  State<BackupScreen> createState() => _BackupScreenState();
}

class _BackupScreenState extends State<BackupScreen>
    with WidgetsBindingObserver {
  static const _files = MethodChannel('memorylens/backup_files');
  bool get _supported => Platform.isIOS || Platform.isAndroid;

  late final MemoryProvider _provider;
  late final BackupService _backup;
  BackupCadence? _cadence;
  DateTime? _lastExport;
  bool _dirty = false;
  bool _scheduled = false;
  bool _busy = false;
  String? _message;

  @override
  void initState() {
    super.initState();
    _provider = context.read<MemoryProvider>();
    _backup = BackupService(_provider.repository.database);
    WidgetsBinding.instance.addObserver(this);
    _refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_busy) _refresh();
  }

  Future<void> _refresh({bool request = false, bool reset = false}) async {
    try {
      final row = await _backup.database.getBackupState();
      final exportedAt = row.readNullable<int>('exported_at');
      final cadence = BackupCadence.values.byName(row.read<String>('cadence'));
      if (!mounted) return;
      setState(() {
        _cadence = cadence;
        _dirty =
            row.readNullable<int>('exported_revision') !=
            row.read<int>('revision');
        _lastExport = exportedAt == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(exportedAt);
      });
      var scheduled = false;
      try {
        scheduled = await NotificationService.syncBackupReminder(
          cadence,
          request: request,
          reset: reset,
        );
        if (request) {
          await NotificationService.syncFutureMemoryReminders(
            await _backup.database.getAllMemories(),
          );
        }
      } on PlatformException {
        _showMessage('MemoryLens could not refresh notifications.');
      }
      if (mounted) setState(() => _scheduled = scheduled);
    } catch (_) {
      _showMessage('MemoryLens could not read backup settings.');
    }
  }

  void _showMessage(String text) {
    if (mounted) setState(() => _message = text);
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      await action();
    } on BackupException catch (error) {
      _showMessage(error.message);
    } on PlatformException catch (error) {
      _showMessage(switch (error.code) {
        'file_too_large' => 'The backup exceeds the 1 GiB file limit.',
        'file_read_failed' => 'The file provider could not read this backup.',
        'file_write_failed' => 'The file provider could not save the backup.',
        _ => 'MemoryLens could not complete this request on this device.',
      });
    } catch (_) {
      _showMessage(
        'MemoryLens could not complete this request. Check the available storage and try again.',
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _transfer({required bool importing}) => _run(() async {
    final password = await showDialog<String>(
      context: context,
      builder: (_) => _BackupPasswordDialog(importing: importing),
    );
    if (password == null || !mounted) return;

    final cache = await getTemporaryDirectory();
    final scratch = await cache.createTemp('memorylens-transfer-');
    try {
      final timestamp = DateTime.now().toUtc().toIso8601String().replaceAll(
        ':',
        '-',
      );
      final file = File(p.join(scratch.path, 'MemoryLens-$timestamp.mlbackup'));
      final args = {'path': file.path, 'limit': BackupService.maxFileBytes};
      if (importing) {
        if (await _files.invokeMethod<bool>('import', args) != true) return;
        final restored = await _backup.restoreFrom(file, password);
        await _provider.loadMemories();
        _showMessage(
          restored.isEmpty
              ? 'Restore complete. No additional memories were needed.'
              : 'Restore complete. Added ${restored.length} memories.',
        );
        try {
          await NotificationService.syncFutureMemoryReminders(restored);
        } catch (_) {
          _showMessage(
            'Restore complete. Some memory reminders could not be scheduled.',
          );
        }
        await _refresh();
      } else {
        final revision = await _backup.exportTo(file, password);
        if (await _files.invokeMethod<bool>('export', args) != true) return;
        await _backup.database.recordBackupExport(
          revision,
          DateTime.now().millisecondsSinceEpoch,
        );
        _showMessage('Backup exported to the location you selected.');
        await _refresh(reset: true);
      }
    } finally {
      try {
        await scratch.delete(recursive: true);
      } on FileSystemException {
        // The temporary copy is encrypted and can be reclaimed by the OS.
      }
    }
  });

  @override
  Widget build(BuildContext context) {
    final exported = _lastExport;
    final locale = MaterialLocalizations.of(context);
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(title: const Text('Backup & Restore')),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Text(
                _cadence == null
                    ? 'Loading backup status…'
                    : exported == null
                    ? 'No successful export on this device yet.'
                    : 'Last successful export ${locale.formatMediumDate(exported)} at '
                          '${locale.formatTimeOfDay(TimeOfDay.fromDateTime(exported))}.',
              ),
              if (exported != null)
                Text(
                  _dirty
                      ? 'Your library or backup settings have changed since that export.'
                      : 'Your library and backup settings are up to date in that export.',
                ),
              const SizedBox(height: 16),
              const Text(
                'Choose where to save your encrypted backup. For a new phone, '
                'save it somewhere you can reach from both devices, such as '
                'iCloud Drive, then open Restore on the new phone.',
              ),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: !_supported || _busy || _cadence == null
                    ? null
                    : () => _transfer(importing: false),
                child: const Text('Export encrypted backup'),
              ),
              OutlinedButton(
                onPressed: !_supported || _busy || _cadence == null
                    ? null
                    : () => _transfer(importing: true),
                child: const Text('Restore from backup'),
              ),
              const Text(
                'Restore adds missing memories and folders and keeps the library '
                'on this phone. If a memory differs, both versions are kept.',
              ),
              if (!_supported)
                const Text(
                  'File import and export are available on iOS and Android.',
                ),
              const SizedBox(height: 24),
              Text(
                'Backup reminders',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const Text('Reminders prompt you to export a file yourself.'),
              const SizedBox(height: 8),
              DropdownButtonFormField<BackupCadence>(
                key: ValueKey(_cadence),
                itemHeight: null,
                initialValue: _cadence,
                isExpanded: true,
                decoration: const InputDecoration(
                  labelText: 'Reminder frequency',
                ),
                items: const [
                  DropdownMenuItem(
                    value: BackupCadence.weekly,
                    child: Text('Weekly'),
                  ),
                  DropdownMenuItem(
                    value: BackupCadence.fortnightly,
                    child: Text('Fortnightly'),
                  ),
                  DropdownMenuItem(
                    value: BackupCadence.monthly,
                    child: Text('Monthly (every 30 days)'),
                  ),
                  DropdownMenuItem(
                    value: BackupCadence.off,
                    child: Text('Off'),
                  ),
                ],
                onChanged: _busy || _cadence == null || !_supported
                    ? null
                    : (cadence) {
                        if (cadence == null) return;
                        _run(() async {
                          await _backup.database.setBackupCadence(cadence.name);
                          await _refresh();
                        });
                      },
              ),
              if (_supported &&
                  _cadence != null &&
                  _cadence != BackupCadence.off &&
                  !_scheduled) ...[
                const Text(
                  'Reminders need notification access in your phone settings.',
                ),
                OutlinedButton(
                  onPressed: _busy
                      ? null
                      : () => _run(() => _refresh(request: true)),
                  child: const Text('Enable notifications'),
                ),
              ],
              if (_busy) ...[
                const SizedBox(height: 12),
                const LinearProgressIndicator(
                  semanticsLabel: 'Backup operation in progress',
                ),
              ],
              if (_message case final message?) ...[
                const SizedBox(height: 12),
                Semantics(liveRegion: true, child: Text(message)),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _BackupPasswordDialog extends StatefulWidget {
  const _BackupPasswordDialog({required this.importing});

  final bool importing;

  @override
  State<_BackupPasswordDialog> createState() => _BackupPasswordDialogState();
}

class _BackupPasswordDialogState extends State<_BackupPasswordDialog> {
  final _form = GlobalKey<FormState>();
  final _password = TextEditingController();
  final _confirmation = TextEditingController();
  bool _hidden = true;

  @override
  void dispose() {
    _password.dispose();
    _confirmation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: Text(widget.importing ? 'Unlock backup' : 'Protect your backup'),
    content: Form(
      key: _form,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.importing
                ? 'Enter the password you chose when you exported this file.'
                : 'Use a unique passphrase of at least 12 characters. Save it in '
                      'your password manager. If you lose it, this backup cannot be restored.',
          ),
          TextFormField(
            controller: _password,
            obscureText: _hidden,
            enableSuggestions: false,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: 'Backup password',
              suffixIcon: IconButton(
                tooltip: _hidden ? 'Show passwords' : 'Hide passwords',
                icon: Icon(_hidden ? Icons.visibility : Icons.visibility_off),
                onPressed: () => setState(() => _hidden = !_hidden),
              ),
            ),
            validator: (value) => (value?.runes.length ?? 0) < 12
                ? 'Enter at least 12 characters.'
                : null,
          ),
          if (!widget.importing)
            TextFormField(
              controller: _confirmation,
              obscureText: _hidden,
              enableSuggestions: false,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: 'Confirm backup password',
              ),
              validator: (value) =>
                  value != _password.text ? 'The passwords differ.' : null,
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: () {
          if (_form.currentState!.validate()) {
            Navigator.pop(context, _password.text);
          }
        },
        child: Text(widget.importing ? 'Choose backup file' : 'Continue'),
      ),
    ],
  );
}

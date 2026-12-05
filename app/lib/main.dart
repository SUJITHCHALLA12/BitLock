import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bitlock_core/bitlock_core.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import 'app/bitlock_shell.dart';
import 'data/local/vault_store.dart';
import 'features/audit/audit_log_screen.dart';
import 'features/share/share_models.dart';
import 'features/vault/import_file_screen.dart';
import 'features/vault/vault_entry.dart';
import 'features/viewer/image_viewer_screen.dart';
import 'features/viewer/pdf_viewer_screen.dart';
import 'features/viewer/text_viewer_screen.dart';
import 'theme/bitlock_theme.dart';

/// Starts the BitLock app.
///
/// Production wiring: [BitLockApp] owns a [VaultStore] rooted in the
/// application documents directory. Creating a vault writes a real
/// verifier container; unlocking derives keys with Argon2id via
/// `bitlock_core` and fails closed on a wrong password; the shell is
/// fed from the store's real entries and audit log. Sharing stays
/// honestly unconfigured (`backendConfigured: false`, no sample
/// shares) until the Phase 3 backend lands.
///
/// When storage is unavailable (for example in widget tests without
/// platform channels), the store stays unset and [BitLockRoot] falls
/// back to its documented UI-preview defaults.
void main() {
  runApp(const BitLockApp());
}

/// Root widget for the BitLock Android application.
class BitLockApp extends StatefulWidget {
  /// Creates the application shell.
  const BitLockApp({super.key});

  @override
  State<BitLockApp> createState() => _BitLockAppState();
}

class _BitLockAppState extends State<BitLockApp> {
  VaultStore? _store;
  bool _hasVault = false;
  List<VaultEntry> _entries = const <VaultEntry>[];
  List<AuditLogEntry> _events = const <AuditLogEntry>[];

  @override
  void initState() {
    super.initState();
    _initStore();
  }

  Future<void> _initStore() async {
    try {
      final docs = await getApplicationDocumentsDirectory();
      final store = VaultStore(Directory('${docs.path}/bitlock'));
      final has = await store.hasVault();
      if (!mounted) {
        return;
      }
      setState(() {
        _store = store;
        _hasVault = has;
      });
    } on Object {
      // Storage unavailable: leave the store unset (UI preview).
    }
  }

  Future<bool> _createVault(String password) async {
    final store = _store;
    if (store == null) {
      return false;
    }
    final ok = await store.createVault(password);
    if (ok) {
      await _refresh();
    }
    return ok;
  }

  Future<bool> _unlockVault(String password) async {
    final store = _store;
    if (store == null) {
      return false;
    }
    final ok = await store.unlock(password);
    if (ok) {
      await _refresh();
    }
    return ok;
  }

  void _onLockVault() {
    _store?.lock();
    if (mounted) {
      setState(() {
        _entries = const <VaultEntry>[];
        _events = const <AuditLogEntry>[];
      });
    }
  }

  Future<void> _refresh() async {
    final store = _store;
    if (store == null || !store.isUnlocked) {
      return;
    }
    final entries = await store.listEntries();
    final names = <String, String>{
      for (final entry in entries) entry.id: entry.name,
    };
    final events = await store.auditEntries(names: names);
    if (!mounted) {
      return;
    }
    setState(() {
      _entries = entries;
      _events = events;
    });
  }

  Future<void> _openEntry(BuildContext context, VaultEntry entry) async {
    final store = _store;
    if (store == null) {
      return;
    }
    try {
      final bytes = await store.readFileBytes(entry);
      if (!context.mounted) {
        return;
      }
      final watermark = 'BitLock protected · ${entry.name}';
      Widget? screen;
      switch (entry.kind) {
        case VaultEntryKind.pdf:
          screen = PdfViewerScreen(
            title: entry.name,
            bytes: Uint8List.fromList(bytes),
            watermarkLabel: watermark,
          );
        case VaultEntryKind.image:
          screen = ImageViewerScreen(
            title: entry.name,
            bytes: Uint8List.fromList(bytes),
            watermarkLabel: watermark,
          );
        case VaultEntryKind.text:
          screen = TextViewerScreen(
            title: entry.name,
            text: utf8.decode(bytes, allowMalformed: true),
            watermarkLabel: watermark,
          );
        case VaultEntryKind.other:
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('This file type cannot be viewed in BitLock yet.'),
            ),
          );
      }
      // The viewers hold their own copies; drop ours.
      bytes.fillRange(0, bytes.length, 0);
      if (screen != null) {
        await Navigator.of(context)
            .push(MaterialPageRoute<void>(builder: (context) => screen!));
      }
      await _refresh();
    } on BitlockIntegrityException {
      if (!context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text("Couldn't open the file. It may be damaged."),
        ),
      );
    } on VaultFileTooLargeException {
      if (!context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('This file is too large to view in the app.'),
        ),
      );
    }
  }

  Future<void> _addFile(BuildContext context) async {
    final store = _store;
    if (store == null) {
      return;
    }
    String? pickedPath;
    final added = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (context) => ImportFileScreen(
          onPickFile: () async {
            final result = await FilePicker.platform.pickFiles();
            if (result == null || result.files.isEmpty) {
              return null;
            }
            final file = result.files.first;
            if (file.path == null) {
              return null;
            }
            pickedPath = file.path;
            return PickedFileInfo(
              name: file.name,
              sizeBytes: file.size,
              mimeLabel: file.extension ?? 'file',
            );
          },
          onConfirmImport: (info) async {
            final path = pickedPath;
            if (path == null) {
              return false;
            }
            try {
              await store.importFile(sourcePath: path, filename: info.name);
              return true;
            } on Object {
              return false;
            }
          },
        ),
      ),
    );
    if (added ?? false) {
      await _refresh();
    }
  }

  @override
  Widget build(BuildContext context) {
    final store = _store;
    return MaterialApp(
      title: 'BitLock',
      theme: BitLockTheme.dark(),
      darkTheme: BitLockTheme.dark(),
      home: BitLockRoot(
        onCreateVault: store == null ? null : _createVault,
        onUnlockVault: store == null ? null : _unlockVault,
        onOpenEntry: store == null ? null : _openEntry,
        onAddFile: store == null ? null : _addFile,
        onLockVault: store == null ? null : _onLockVault,
        hasVault: _hasVault,
        entries: store == null ? null : _entries,
        shares: store == null ? null : const <ShareGrant>[],
        events: store == null ? null : _events,
        backendConfigured: false,
      ),
    );
  }
}

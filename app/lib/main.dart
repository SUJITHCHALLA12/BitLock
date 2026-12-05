import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bitlock_core/bitlock_core.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import 'app/bitlock_shell.dart';
import 'app/deep_link_service.dart';
import 'data/local/settings_store.dart';
import 'data/local/vault_store.dart';
import 'features/audit/audit_log_screen.dart';
import 'features/settings/settings_screen.dart';
import 'features/share/share_models.dart';
import 'features/vault/file_details_screen.dart';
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
/// fed from the store's real entries and audit log. Opening an entry
/// routes to its details screen, whose View / Export / Rename /
/// Delete actions call the store; settings persist through a
/// [SettingsStore]; share deep links route to the Received tab.
/// Sharing stays honestly unconfigured (`backendConfigured: false`,
/// no sample shares) until the sharing backend lands.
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
  SettingsStore? _settingsStore;
  BitLockSettingsData _settings = const BitLockSettingsData();
  final DeepLinkService _deepLinks = const DeepLinkService();
  String? _pendingShareLink;
  bool _hasVault = false;
  List<VaultEntry> _entries = const <VaultEntry>[];
  List<AuditLogEntry> _events = const <AuditLogEntry>[];

  @override
  void initState() {
    super.initState();
    _deepLinks.setLinkHandler(_onShareLink);
    unawaited(
      _deepLinks.initialLink().then((String? link) {
        if (link != null) {
          _onShareLink(link);
        }
      }),
    );
    _initStore();
  }

  void _onShareLink(String link) {
    if (!mounted) {
      _pendingShareLink = link;
      return;
    }
    setState(() {
      _pendingShareLink = link;
    });
  }

  Future<void> _initStore() async {
    try {
      final docs = await getApplicationDocumentsDirectory();
      final root = Directory('${docs.path}/bitlock');
      final store = VaultStore(root);
      final settingsStore = SettingsStore(File('${root.path}/settings.json'));
      final settings = await settingsStore.load();
      // Sweep decrypted viewing temp files left behind by a crashed
      // or killed session before anything can open a new one.
      await store.clearViewTempFiles();
      final has = await store.hasVault();
      if (!mounted) {
        return;
      }
      setState(() {
        _store = store;
        _settingsStore = settingsStore;
        _settings = settings;
        _hasVault = has;
      });
    } on Object {
      // Storage unavailable: leave the store unset (UI preview).
    }
  }

  void _onSettingsChanged(BitLockSettingsData data) {
    _settings = data;
    final settingsStore = _settingsStore;
    if (settingsStore != null) {
      unawaited(settingsStore.save(data));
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

  /// Entry tap: route to the details screen, whose actions are
  /// wired to the store here.
  Future<void> _openEntry(BuildContext context, VaultEntry entry) async {
    final store = _store;
    if (store == null) {
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext detailsContext) => FileDetailsScreen(
          entry: entry,
          onView: () => _viewEntry(detailsContext, entry),
          onExport: () => _exportEntry(context, entry),
          onShare: () => _shareEntry(context),
          onRename: (String newName) =>
              _renameEntry(context, detailsContext, entry, newName),
          onDelete: () => _deleteEntry(context, detailsContext, entry),
        ),
      ),
    );
    await _refresh();
  }

  Future<void> _renameEntry(
    BuildContext context,
    BuildContext detailsContext,
    VaultEntry entry,
    String newName,
  ) async {
    final store = _store;
    if (store == null) {
      return;
    }
    try {
      final updated = await store.renameEntry(entry, newName);
      if (detailsContext.mounted) {
        Navigator.of(detailsContext).pop();
      }
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Renamed to "${updated.name}".')),
        );
      }
    } on Object {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text("Couldn't rename the file.")),
        );
      }
    }
    await _refresh();
  }

  Future<void> _deleteEntry(
    BuildContext context,
    BuildContext detailsContext,
    VaultEntry entry,
  ) async {
    final store = _store;
    if (store == null) {
      return;
    }
    await store.deleteEntry(entry);
    if (detailsContext.mounted) {
      Navigator.of(detailsContext).pop();
    }
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Deleted "${entry.name}" from the vault.')),
      );
    }
    await _refresh();
  }

  /// Export: the user picks a folder, then the store streams the
  /// decryption there through the core (which refuses to overwrite
  /// an existing file — that refusal surfaces as the failure
  /// message below).
  Future<void> _exportEntry(BuildContext context, VaultEntry entry) async {
    final store = _store;
    if (store == null) {
      return;
    }
    String? directory;
    try {
      directory = await FilePicker.platform.getDirectoryPath();
    } on Object {
      directory = null;
    }
    if (directory == null) {
      return;
    }
    try {
      await store.exportFile(entry, '$directory/${entry.name}');
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Exported an unprotected copy of "${entry.name}".'),
          ),
        );
      }
    } on Object {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              "Couldn't export — a file with that name may already "
              'exist in that folder, or the folder is not writable.',
            ),
          ),
        );
      }
    }
    await _refresh();
  }

  void _shareEntry(BuildContext context) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text(
          'Sharing is not configured yet — no share was created.',
        ),
      ),
    );
  }

  /// Controlled viewing: decrypt through the store (in memory for
  /// small entries, a temp file for large ones) and route by kind
  /// to the matching viewer. A temp file is deleted as soon as its
  /// viewer route closes.
  Future<void> _viewEntry(BuildContext context, VaultEntry entry) async {
    final store = _store;
    if (store == null) {
      return;
    }
    final VaultViewContent content;
    try {
      content = await store.openForViewing(entry);
    } on BitlockIntegrityException {
      if (!context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text("Couldn't open the file. It may be damaged."),
        ),
      );
      return;
    }
    if (!context.mounted) {
      if (content is VaultViewFile) {
        await store.deleteViewFile(content.file);
      }
      return;
    }
    final watermark = 'BitLock protected · ${entry.name}';
    Widget? screen;
    File? tempFile;
    switch (content) {
      case VaultViewBytes(bytes: final bytes):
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
            screen = null;
        }
        // The viewers hold their own copies; drop ours.
        bytes.fillRange(0, bytes.length, 0);
      case VaultViewFile(file: final file):
        tempFile = file;
        switch (entry.kind) {
          case VaultEntryKind.pdf:
            screen = PdfViewerScreen.file(
              title: entry.name,
              filePath: file.path,
              watermarkLabel: watermark,
            );
          case VaultEntryKind.image:
            screen = ImageViewerScreen.file(
              title: entry.name,
              file: file,
              watermarkLabel: watermark,
            );
          case VaultEntryKind.text:
            screen = await _textPreviewScreen(entry, file, watermark);
          case VaultEntryKind.other:
            screen = null;
        }
    }
    if (screen == null) {
      if (tempFile != null) {
        await store.deleteViewFile(tempFile);
      }
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('This file type cannot be viewed in BitLock yet.'),
          ),
        );
      }
      await _refresh();
      return;
    }
    if (!context.mounted) {
      if (tempFile != null) {
        await store.deleteViewFile(tempFile);
      }
      return;
    }
    await Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (context) => screen!));
    if (tempFile != null) {
      await store.deleteViewFile(tempFile);
    }
    await _refresh();
  }

  /// Builds the text viewer for a large entry decrypted to [file]:
  /// reads at most the in-memory view limit and marks the preview
  /// truncated when the file is larger, rather than loading the
  /// whole plaintext to show it.
  Future<TextViewerScreen> _textPreviewScreen(
    VaultEntry entry,
    File file,
    String watermark,
  ) async {
    final length = await file.length();
    final truncated = length > VaultStore.maxViewBytes;
    final builder = BytesBuilder(copy: false);
    await for (final chunk in file.openRead(
      0,
      truncated ? VaultStore.maxViewBytes : length,
    )) {
      builder.add(chunk);
    }
    return TextViewerScreen(
      title: entry.name,
      text: utf8.decode(builder.takeBytes(), allowMalformed: true),
      watermarkLabel: watermark,
      notice: truncated
          ? 'Preview truncated: this file is larger than the in-app '
              'preview limit. Export it to read the whole file.'
          : null,
    );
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
        initialSettings: _settings,
        onSettingsChanged: store == null ? null : _onSettingsChanged,
        onClearTempFiles:
            store == null ? null : () => store.clearViewTempFiles(),
        shareLink: _pendingShareLink,
        onShareLinkConsumed: () {
          if (mounted) {
            setState(() {
              _pendingShareLink = null;
            });
          }
        },
      ),
    );
  }
}

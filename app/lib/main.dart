import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bitlock_core/bitlock_core.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import 'app/bitlock_shell.dart';
import 'app/deep_link_service.dart';
import 'app/incoming_file_service.dart';
import 'app/share_link.dart';
import 'data/local/biometric_service.dart';
import 'data/local/settings_store.dart';
import 'data/local/share_store.dart';
import 'data/local/vault_store.dart';
import 'data/remote/cloud_service.dart';
import 'data/remote/cloud_transport.dart';
import 'features/audit/audit_log_screen.dart';
import 'features/settings/settings_screen.dart';
import 'features/share/create_share_screen.dart';
import 'features/share/received_files_screen.dart';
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
/// format-v2 manifest + verifier; unlocking unwraps the vault DEK
/// with Argon2id via `bitlock_core` (migrating a legacy v1 vault on
/// first unlock) and fails closed on a wrong password; biometric
/// unlock, when enrolled, releases the same vault DEK through the
/// Android Keystore. The shell is fed from the store's real entries
/// and audit log. Opening an entry routes to its details screen,
/// whose View / Export / Rename / Delete actions call the store;
/// settings persist through a [SettingsStore]; share deep links
/// route to the Received tab. Sharing is local-first (DECISIONS
/// #15): a [ShareStore] over the same root creates encrypted share
/// packages, records the real grants, and redeems received packages
/// into the vault. Since Phase 4 an optional zero-knowledge cloud
/// layer (DECISIONS #16) can also back up the vault's ciphertext
/// (manifest included, biometric blob never) and relay share
/// packages through Supabase, configured only by dart-defines; it
/// never sees a password, a key, or a plaintext byte, and no sample
/// shares are shown.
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

class _BitLockAppState extends State<BitLockApp>
    with WidgetsBindingObserver {
  VaultStore? _store;
  SettingsStore? _settingsStore;
  ShareStore? _shareStore;
  CloudService? _cloudService;
  ShareCreation? _pendingUploadCreation;
  ShareDraft? _pendingUploadDraft;
  BitLockSettingsData _settings = const BitLockSettingsData();
  final BiometricService _biometric = const BiometricService();

  /// Whether the unlock screen may offer biometrics: the setting
  /// is on, a wrapped blob exists, and no migration is pending.
  /// Checked against disk, never assumed from the setting alone.
  bool _biometricReady = false;

  /// Auto-lock request counter handed to the shell; incremented
  /// when the auto-lock delay elapses in the background.
  int _lockRequest = 0;

  /// When the app last went to the background, for auto-lock.
  DateTime? _pausedAt;
  final DeepLinkService _deepLinks = const DeepLinkService();
  final IncomingFileService _incomingFiles = const IncomingFileService();
  final GlobalKey<ScaffoldMessengerState> _messengerKey =
      GlobalKey<ScaffoldMessengerState>();
  String? _pendingShareLink;
  String? _pendingSharePackagePath;
  bool _hasVault = false;
  List<VaultEntry> _entries = const <VaultEntry>[];
  List<AuditLogEntry> _events = const <AuditLogEntry>[];
  List<ShareGrant> _shares = const <ShareGrant>[];
  List<ShareGrant> _receivedShares = const <ShareGrant>[];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _deepLinks.setLinkHandler(_onShareLink);
    unawaited(
      _deepLinks.initialLink().then((String? link) {
        if (link != null) {
          _onShareLink(link);
        }
      }),
    );
    _incomingFiles.setFileHandler(
      (String path) => unawaited(_onIncomingFile(path)),
    );
    unawaited(
      _incomingFiles.initialFile().then((String? path) {
        if (path != null) {
          unawaited(_onIncomingFile(path));
        }
      }),
    );
    _initStore();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// Auto-lock (Settings → "Auto-lock after"): the setting was
  /// previously stored but never acted on. When the app goes to
  /// the background, the elapsed time starts counting; on return,
  /// if it meets the configured delay the vault locks through the
  /// shell's lock request. "Immediately" (0) locks as soon as the
  /// app leaves the foreground.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final store = _store;
    if (store == null || !store.isUnlocked) {
      _pausedAt = null;
      return;
    }
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        _pausedAt = DateTime.now();
        if (_settings.autoLockMinutes <= 0) {
          _requestAutoLock();
        }
      case AppLifecycleState.resumed:
        final pausedAt = _pausedAt;
        _pausedAt = null;
        if (pausedAt != null &&
            _settings.autoLockMinutes > 0 &&
            DateTime.now().difference(pausedAt).inMinutes >=
                _settings.autoLockMinutes) {
          _requestAutoLock();
        }
      case AppLifecycleState.inactive:
      case AppLifecycleState.detached:
        break;
    }
  }

  void _requestAutoLock() {
    if (!mounted) {
      _lockRequest += 1;
      return;
    }
    setState(() {
      _lockRequest += 1;
    });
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

  /// A file handed over by another app (a `.bitlock` attachment
  /// opened with BitLock). Screened before routing — the manifest
  /// can only filter by the generic binary MIME type, so any app
  /// can offer BitLock any file; a file that does not carry the
  /// container header is refused here with a plain message instead
  /// of failing later as a "wrong passcode". A file that passes is
  /// routed to the Received tab preselected; redemption (with its
  /// own authentication) is still the user's explicit tap.
  Future<void> _onIncomingFile(String path) async {
    final File file = File(path);
    var ok = false;
    try {
      if (await file.exists() && await file.length() >= 5) {
        final handle = await file.open();
        try {
          final Uint8List head = await handle.read(5);
          ok = IncomingFileService.looksLikeContainerHeader(head);
        } finally {
          await handle.close();
        }
      }
    } on Object {
      ok = false;
    }
    if (!ok) {
      _messengerKey.currentState?.showSnackBar(
        const SnackBar(
          content: Text(
            'That file is not a BitLock share package, so it was '
            'not opened.',
          ),
        ),
      );
      return;
    }
    if (!mounted) {
      _pendingSharePackagePath = path;
      return;
    }
    setState(() {
      _pendingSharePackagePath = path;
    });
  }

  Future<void> _initStore() async {
    try {
      final docs = await getApplicationDocumentsDirectory();
      final root = Directory('${docs.path}/bitlock');
      final store = VaultStore(
        root,
        freeSpaceBytes: _biometric.freeSpaceBytes,
      );
      final settingsStore = SettingsStore(File('${root.path}/settings.json'));
      final shareStore = ShareStore(root);
      final cloudService = CloudService.fromEnvironment(root);
      var settings = await settingsStore.load();
      // Sweep decrypted viewing temp files left behind by a crashed
      // or killed session before anything can open a new one.
      await store.clearViewTempFiles();
      final has = await store.hasVault();
      // Reconcile a stale biometric-enabled setting with no blob
      // (upgrade/restore): turn it off and persist, so Settings
      // never claims an enrolment that does not exist.
      if (settings.biometricUnlock && !await store.hasBiometricBlob()) {
        settings = settings.copyWith(biometricUnlock: false);
        await settingsStore.save(settings);
      }
      final biometricReady = settings.biometricUnlock &&
          await store.hasBiometricBlob() &&
          !await store.migrationPending;
      if (!mounted) {
        return;
      }
      setState(() {
        _store = store;
        _settingsStore = settingsStore;
        _shareStore = shareStore;
        _cloudService = cloudService;
        _settings = settings;
        _hasVault = has;
        _biometricReady = biometricReady;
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
    unawaited(_refreshBiometricReady());
  }

  Future<void> _refreshBiometricReady() async {
    final store = _store;
    if (store == null) {
      return;
    }
    final ready = _settings.biometricUnlock &&
        await store.hasBiometricBlob() &&
        !await store.migrationPending;
    if (mounted && ready != _biometricReady) {
      setState(() {
        _biometricReady = ready;
      });
    }
  }

  /// Settings biometric toggle. Enrolment wraps the unlocked
  /// vault DEK under a fresh Keystore key (prompt-bound); disable
  /// deletes the key and the blob. Returns true only when the
  /// change really happened, so the toggle stays honest.
  Future<bool> _biometricToggle(bool enable) async {
    final store = _store;
    if (store == null) {
      return false;
    }
    if (!enable) {
      await _biometric.disable();
      await store.clearBiometricBlob();
      await _refreshBiometricReady();
      return true;
    }
    if (!store.isUnlocked || await store.migrationPending) {
      return false;
    }
    final dek = store.vaultDekForBiometricEnroll();
    final vaultId = store.vaultId;
    if (dek == null || vaultId == null) {
      return false;
    }
    try {
      if (!await _biometric.isAvailable()) {
        return false;
      }
      final blob = await _biometric.enroll(dek, vaultId);
      if (blob == null) {
        return false;
      }
      await store.saveBiometricBlob(blob);
      return true;
    } finally {
      dek.fillRange(0, dek.length, 0);
    }
  }

  /// Biometric unlock from the unlock screen. An invalidated
  /// Keystore key (enrolment changed) wipes the blob, turns the
  /// setting off, and falls back to the password field.
  Future<bool> _biometricUnlock() async {
    final store = _store;
    if (store == null) {
      return false;
    }
    final blob = await store.readBiometricBlob();
    final vaultId = await store.manifestVaultId();
    if (blob == null || vaultId == null) {
      return false;
    }
    final List<int>? dek;
    try {
      dek = await _biometric.unlock(blob, vaultId);
    } on BiometricInvalidatedException {
      await store.clearBiometricBlob(audit: false);
      _settings = _settings.copyWith(biometricUnlock: false);
      final settingsStore = _settingsStore;
      if (settingsStore != null) {
        unawaited(settingsStore.save(_settings));
      }
      await _refreshBiometricReady();
      _messengerKey.currentState?.showSnackBar(
        const SnackBar(
          content: Text(
            'Your fingerprint settings changed, so biometric '
            'unlock was turned off. Unlock with your password, '
            'then turn it on again in Settings if you want it.',
          ),
        ),
      );
      return false;
    }
    if (dek == null) {
      return false;
    }
    final ok = await store.unlockWithVaultDek(dek);
    if (ok) {
      await _refresh();
    }
    return ok;
  }

  Future<bool> _changePassword(String current, String next) async {
    final store = _store;
    if (store == null) {
      return false;
    }
    return store.changePassword(current, next);
  }

  /// Whether cloud actions may run right now: the build carries
  /// configuration and the user has enabled cloud in Settings.
  /// Checked at call time, so turning the switch off stops cloud
  /// traffic immediately.
  bool get _cloudReady {
    final cloud = _cloudService;
    return cloud != null && cloud.isConfigured && _settings.cloudEnabled;
  }

  /// Establishes (or refreshes) the cloud session and reports the
  /// checked outcome for the Settings status line. Runs when the
  /// user turns cloud on and when Settings opens with cloud on —
  /// the moments where "cloud is on" must mean "the server was
  /// reached" (DECISIONS #18).
  Future<CloudConnectResult> _cloudConnect() async {
    final cloud = _cloudService;
    if (cloud == null) {
      return const CloudConnectResult.notConfigured();
    }
    return cloud.connect();
  }

  Future<String> _cloudBackUp() async {
    final cloud = _cloudService;
    if (cloud == null || !cloud.isConfigured) {
      return 'Cloud is not configured in this build.';
    }
    if (!_settings.cloudEnabled) {
      return 'Cloud backup is turned off in Settings.';
    }
    try {
      // Verify (or refresh) the session first, so a backup never
      // starts on a session nobody has checked.
      final connect = await cloud.connect();
      if (!connect.isConnected) {
        return 'Cloud connection failed: '
            '${connect.message ?? 'the cloud service did not answer.'}';
      }
      final result = await cloud.backupVault();
      final now = DateTime.now().toLocal();
      final hh = now.hour.toString().padLeft(2, '0');
      final mm = now.minute.toString().padLeft(2, '0');
      return 'Backed up ${result.files} encrypted containers '
          '(${result.totalBytes} bytes) at $hh:$mm. Only ciphertext '
          'left this device.';
    } on CloudException catch (e) {
      return e.message;
    } on Object {
      return 'Backup failed. Check your connection and try again.';
    }
  }

  Future<List<CloudObjectInfo>> _cloudListBackups() async {
    final cloud = _cloudService;
    if (!_cloudReady || cloud == null) {
      return const <CloudObjectInfo>[];
    }
    return cloud.listBackups();
  }

  Future<String> _cloudRestore() async {
    final cloud = _cloudService;
    if (cloud == null || !cloud.isConfigured) {
      return 'Cloud is not configured in this build.';
    }
    if (!_settings.cloudEnabled) {
      return 'Cloud backup is turned off in Settings.';
    }
    try {
      await cloud.restoreBackup();
    } on CloudException catch (e) {
      return e.message;
    } on Object {
      return 'Restore failed. Your current vault is untouched.';
    }
    // The restored vault has its own password; drop the current
    // session so the normal unlock flow takes over. Biometric
    // enrolment does not survive a restore (device-local key).
    _onLockVault();
    await _refreshBiometricReady();
    return 'Backup restored. Unlock with the backup vault\u2019s '
        'password.';
  }

  /// Uploads the most recently created share package to the cloud
  /// relay (CreateShareScreen's "Upload for recipient"). For a
  /// token share the share token doubles as the fetch credential,
  /// so the returned code both fetches and opens the package; for
  /// a passcode share the service generates a separate download
  /// token and the passcode still gates opening.
  ///
  /// Every failure returns its specific reason (owner report,
  /// 2026-12-05: a bare null made "cloud off in Settings"
  /// indistinguishable from a network failure, so the owner could
  /// not tell whether the upload had worked or why not).
  Future<ShareUploadResult> _uploadShareForRecipient() async {
    final cloud = _cloudService;
    final creation = _pendingUploadCreation;
    final draft = _pendingUploadDraft;
    if (cloud == null || creation == null || draft == null) {
      return const ShareUploadResult.failure(
        'The upload is unavailable right now. Create the share '
        'again and try uploading straight away.',
      );
    }
    if (!cloud.isConfigured) {
      return const ShareUploadResult.failure(
        'Cloud is not configured in this build, so there is '
        'nowhere to upload to.',
      );
    }
    if (!_settings.cloudEnabled) {
      return const ShareUploadResult.failure(
        'Cloud is turned off. Turn on Cloud in Settings, then '
        'come back and tap Upload again.',
      );
    }
    try {
      String? relayCredential;
      if (!draft.hasPasscode) {
        relayCredential = ShareLinks.valueFrom(creation.link);
      }
      final upload = await cloud.uploadSharePackage(
        packageFile: creation.packageFile,
        relayCredential: relayCredential,
        expiresAt: draft.expiresAt,
      );
      await cloud.noteShareUpload(creation.grant.id, upload.objectId);
      return ShareUploadResult.success(upload.code);
    } on CloudException catch (e) {
      return ShareUploadResult.failure(e.message);
    } on Object {
      return const ShareUploadResult.failure(
        'Upload failed. Check your connection and try again.',
      );
    }
  }

  /// Sends the most recently created share package through the
  /// platform share sheet as a document attachment (WhatsApp,
  /// Telegram, …). What leaves the device is the encrypted
  /// package itself — the same ciphertext the cloud relay
  /// carries; the temp copy lives in the cache directory under
  /// the shared file's display name plus `.bitlock`, matching
  /// the folder hand-off's naming (the name is the sender's own
  /// label for the file; the container's metadata stays
  /// encrypted inside it).
  Future<String?> _sendSharePackageFile() async {
    final creation = _pendingUploadCreation;
    if (creation == null) {
      return 'The share package is unavailable. Create the share '
          'again and try sending straight away.';
    }
    try {
      final temp = await getTemporaryDirectory();
      final outDir = Directory('${temp.path}/bitlock-share-out');
      await outDir.create(recursive: true);
      final String safeName = creation.grant.fileName.replaceAll(
        RegExp(r'[^A-Za-z0-9._-]'),
        '_',
      );
      final File dest = File('${outDir.path}/$safeName.bitlock');
      await creation.packageFile.copy(dest.path);
      final String? value = ShareLinks.valueFrom(creation.link);
      await SharePlus.instance.share(
        ShareParams(
          files: <XFile>[XFile(dest.path)],
          text: value == null
              ? null
              : ShareLinks.shareMessage(
                  value,
                  passcodeProtected:
                      _pendingUploadDraft?.hasPasscode ?? false,
                ),
          subject: 'BitLock encrypted share package',
        ),
      );
      return null;
    } on Object {
      return 'The share sheet could not be opened. The package '
          'file was saved when the share was created — you can '
          'send it from that folder instead.';
    }
  }

  /// Fetches a share package by cloud share code (Received tab).
  Future<CloudShareFetch?> _fetchCloudShare(String code) async {
    final cloud = _cloudService;
    if (!_cloudReady || cloud == null) {
      return null;
    }
    try {
      return await cloud.fetchSharePackage(code);
    } on Object {
      return null;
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
      await _refreshBiometricReady();
    }
    return ok;
  }

  void _onLockVault() {
    _store?.lock();
    if (mounted) {
      setState(() {
        _entries = const <VaultEntry>[];
        _events = const <AuditLogEntry>[];
        _shares = const <ShareGrant>[];
        _receivedShares = const <ShareGrant>[];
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
    final shareStore = _shareStore;
    List<ShareGrant> shares = const <ShareGrant>[];
    List<ShareGrant> received = const <ShareGrant>[];
    if (shareStore != null) {
      shares = await shareStore.grants(namesById: names);
      received = await shareStore.receivedShares(namesById: names);
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _entries = entries;
      _events = events;
      _shares = shares;
      _receivedShares = received;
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
          onShare: () => _shareEntry(context, entry),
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

  /// Share: route to the create-share screen; its callback builds
  /// the encrypted package through the [ShareStore], records the
  /// grant, and offers the package file for hand-off (the owner
  /// picks a folder, exactly like Export, and sends the file from
  /// there). Returns the share link, or null when creation failed.
  Future<void> _shareEntry(BuildContext context, VaultEntry entry) async {
    final store = _store;
    final shareStore = _shareStore;
    if (store == null || shareStore == null) {
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext shareContext) => CreateShareScreen(
          fileName: entry.name,
          onCreate: (ShareDraft draft) => _createShare(entry, draft),
          onUploadForRecipient:
              (_cloudService?.isConfigured ?? false)
                  ? _uploadShareForRecipient
                  : null,
          onSendPackageFile: _sendSharePackageFile,
        ),
      ),
    );
    await _refresh();
  }

  Future<String?> _createShare(VaultEntry entry, ShareDraft draft) async {
    final store = _store;
    final shareStore = _shareStore;
    if (store == null || shareStore == null) {
      return null;
    }
    final ShareCreation creation;
    try {
      creation = await shareStore.createShare(
        vault: store,
        entry: entry,
        draft: draft,
      );
    } on Object {
      return null;
    }
    // Retain for the create screen's "Upload for recipient" action,
    // which runs after this returns the link.
    _pendingUploadCreation = creation;
    _pendingUploadDraft = draft;
    // Hand-off: copy the package into a folder the owner picks, so
    // they can send it with any app. Skipping the pick leaves the
    // package in the app's shares directory and the grant recorded;
    // the link is still returned and shown.
    try {
      final String? directory = await FilePicker.platform.getDirectoryPath();
      if (directory != null) {
        File dest = File('$directory/${entry.name}.bitlock');
        var attempt = 1;
        while (await dest.exists()) {
          attempt += 1;
          dest = File('$directory/${entry.name} ($attempt).bitlock');
        }
        await creation.packageFile.copy(dest.path);
      }
    } on Object {
      // The share exists even if the hand-off copy could not be
      // written; the create screen still shows the link.
    }
    await _refresh();
    return creation.link;
  }

  Future<bool> _revokeShare(ShareGrant grant) async {
    final shareStore = _shareStore;
    if (shareStore == null) {
      return false;
    }
    final bool ok = await shareStore.revoke(grant.id);
    if (ok) {
      // Best-effort: also revoke the cloud-relay copy when this
      // device uploaded one. The local revocation stands either
      // way, and a package already fetched is governed by
      // DECISIONS #15.
      final cloud = _cloudService;
      if (cloud != null) {
        await cloud.revokeShareForGrant(grant.id);
      }
    }
    await _refresh();
    return ok;
  }

  Future<void> _copyShareLink(ShareGrant grant) async {
    final shareStore = _shareStore;
    if (shareStore == null) {
      return;
    }
    final String? link = await shareStore.linkFor(grant);
    if (link != null) {
      await Clipboard.setData(ClipboardData(text: link));
    }
  }

  Future<String?> _pickSharePackage() async {
    try {
      final result = await FilePicker.platform.pickFiles();
      if (result == null || result.files.isEmpty) {
        return null;
      }
      return result.files.first.path;
    } on Object {
      return null;
    }
  }

  /// Redeems a received package: the credential is the passcode
  /// when the user typed one, otherwise the token carried by the
  /// share link itself. The store checks any grant record this
  /// device holds, decrypts on-device, and imports into the vault.
  Future<RedeemResult> _redeemPackage(
    String link,
    String? passcode,
    String packagePath,
  ) async {
    final store = _store;
    final shareStore = _shareStore;
    if (store == null || shareStore == null) {
      return RedeemResult.backendUnavailable;
    }
    String? credential = passcode;
    if (credential == null || credential.isEmpty) {
      // Accepts the bitlock:// link, the https landing URL, or a
      // bare code — every shape ShareLinks recognises.
      credential = ShareLinks.valueFrom(link);
    }
    if (credential == null || credential.isEmpty) {
      return RedeemResult.invalid;
    }
    final ShareRedeem redeem = await shareStore.redeem(
      vault: store,
      packagePath: packagePath,
      credential: credential,
    );
    await _refresh();
    switch (redeem.outcome) {
      case ShareRedeemOutcome.success:
        return RedeemResult.success;
      case ShareRedeemOutcome.expired:
        return RedeemResult.expired;
      case ShareRedeemOutcome.revoked:
        return RedeemResult.revoked;
      case ShareRedeemOutcome.exhausted:
        return RedeemResult.exhausted;
      case ShareRedeemOutcome.invalid:
        return RedeemResult.invalid;
      case ShareRedeemOutcome.authFailed:
        return RedeemResult.authFailed;
    }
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
      scaffoldMessengerKey: _messengerKey,
      theme: BitLockTheme.dark(),
      darkTheme: BitLockTheme.dark(),
      home: BitLockRoot(
        onCreateVault: store == null ? null : _createVault,
        onUnlockVault: store == null ? null : _unlockVault,
        onBiometricUnlock:
            store == null || !_biometricReady ? null : _biometricUnlock,
        onBiometricToggle: store == null ? null : _biometricToggle,
        onChangePassword: store == null ? null : _changePassword,
        onOpenEntry: store == null ? null : _openEntry,
        onAddFile: store == null ? null : _addFile,
        onLockVault: store == null ? null : _onLockVault,
        lockRequest: _lockRequest,
        hasVault: _hasVault,
        entries: store == null ? null : _entries,
        shares: store == null ? null : _shares,
        incomingShares: _receivedShares,
        events: store == null ? null : _events,
        backendConfigured: store != null,
        onRevokeShare: store == null ? null : _revokeShare,
        onCopyShareLink: store == null ? null : _copyShareLink,
        onPickSharePackage: store == null ? null : _pickSharePackage,
        onRedeemPackage: store == null ? null : _redeemPackage,
        initialSettings: _settings,
        onSettingsChanged: store == null ? null : _onSettingsChanged,
        onClearTempFiles: store == null
            ? null
            : () async {
                var cleared = await store.clearViewTempFiles();
                final cloud = _cloudService;
                if (cloud != null) {
                  cleared += await cloud.clearDownloads();
                }
                return cleared;
              },
        cloudConfigured: _cloudService?.isConfigured ?? false,
        onCloudConnect: store == null ? null : _cloudConnect,
        onCloudBackUp: store == null ? null : _cloudBackUp,
        onCloudRestore: store == null ? null : _cloudRestore,
        onCloudListBackups: store == null ? null : _cloudListBackups,
        onFetchCloudShare: store == null ? null : _fetchCloudShare,
        shareLink: _pendingShareLink,
        onShareLinkConsumed: () {
          if (mounted) {
            setState(() {
              _pendingShareLink = null;
            });
          }
        },
        sharePackagePath: _pendingSharePackagePath,
        onSharePackageConsumed: () {
          if (mounted) {
            setState(() {
              _pendingSharePackagePath = null;
            });
          }
        },
      ),
    );
  }
}

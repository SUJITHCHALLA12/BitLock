import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/remote/cloud_service.dart';
import '../features/audit/audit_log_screen.dart';
import '../features/dashboard/dashboard_screen.dart';
import '../features/onboarding/create_vault_screen.dart';
import '../features/onboarding/onboarding_screen.dart';
import '../features/onboarding/splash_screen.dart';
import '../features/settings/settings_screen.dart';
import '../features/share/received_files_screen.dart';
import '../features/share/share_management_screen.dart';
import '../features/share/share_models.dart';
import '../features/vault/sample_vault_data.dart';
import '../features/vault/unlock_vault_screen.dart';
import '../features/vault/vault_entry.dart';
import '../features/vault/vault_home_screen.dart';

/// Stages of the root flow.
enum _RootStage {
  /// Splash is showing.
  splash,

  /// First-run onboarding is showing.
  onboarding,

  /// Vault creation is showing.
  createVault,

  /// Unlock is showing.
  unlock,

  /// The unlocked shell is showing.
  shell,
}

/// Root of the BitLock flow: splash → onboarding/create (first run)
/// or unlock (returning) → the tabbed shell.
///
/// This widget owns navigation state only. Creating and unlocking a
/// vault are delegated to [onCreateVault] / [onUnlockVault] /
/// [onBiometricUnlock]; when they are omitted, clearly-marked
/// UI-preview defaults are used (see `main.dart`): they accept any
/// non-empty password so the UI can be walked through, and are NOT
/// a real vault. Real wiring must derive keys with Argon2id via
/// `bitlock_core` and return `false` on any failure. Biometric
/// unlock, when wired, releases the format-v2 vault DEK through
/// the Android Keystore (CryptoObject-bound); it is an alternative
/// to the password, not a second factor.
class BitLockRoot extends StatefulWidget {
  /// Creates the root flow widget.
  const BitLockRoot({
    this.onCreateVault,
    this.onUnlockVault,
    this.onBiometricUnlock,
    this.onBiometricToggle,
    this.onChangePassword,
    this.onOpenEntry,
    this.onAddFile,
    this.onLockVault,
    this.hasVault = false,
    this.entries,
    this.shares,
    this.events,
    this.incomingShares = const <ShareGrant>[],
    this.backendConfigured = false,
    this.initialSettings = const BitLockSettingsData(),
    this.onSettingsChanged,
    this.onClearTempFiles,
    this.shareLink,
    this.onShareLinkConsumed,
    this.sharePackagePath,
    this.onSharePackageConsumed,
    this.onRevokeShare,
    this.onCopyShareLink,
    this.onPickSharePackage,
    this.onRedeemPackage,
    this.lockRequest = 0,
    this.cloudConfigured = false,
    this.onCloudConnect,
    this.onCloudBackUp,
    this.onCloudRestore,
    this.onCloudListBackups,
    this.onFetchCloudShare,
    super.key,
  });

  /// Creates a vault from a chosen password. Returns `true` on
  /// success. When null, a UI-preview default is used.
  final Future<bool> Function(String password)? onCreateVault;

  /// Attempts to unlock with a password. Returns `true` on success.
  /// When null, a UI-preview default is used.
  final Future<bool> Function(String password)? onUnlockVault;

  /// Attempts biometric unlock (format-v2 vault DEK release).
  /// When null, no biometric button is shown on the unlock screen.
  final Future<bool> Function()? onBiometricUnlock;

  /// Enrols or disables biometric unlock from Settings. Returns
  /// true only when the change really happened, so the toggle
  /// never claims a state the Keystore does not back.
  final Future<bool> Function(bool enable)? onBiometricToggle;

  /// Changes the vault password (format-v2 re-wrap). Returns true
  /// only when the current password verified and the new wrapper
  /// committed.
  final Future<bool> Function(String current, String next)? onChangePassword;

  /// Opens a vault entry (decrypt and route to its viewer). Supplied
  /// by the production wiring; when null, opening an entry does
  /// nothing, as in the UI preview.
  final Future<void> Function(BuildContext context, VaultEntry entry)?
      onOpenEntry;

  /// Starts the add-file flow. Supplied by the production wiring;
  /// when null, the add action does nothing, as in the UI preview.
  final Future<void> Function(BuildContext context)? onAddFile;

  /// Notified when the user locks the vault, so the wiring layer can
  /// drop session state (keys, cached entries) at the same moment.
  final VoidCallback? onLockVault;

  /// External lock request counter (auto-lock): when this value
  /// changes while the shell is showing, the root locks exactly as
  /// if the user tapped Lock. The wiring layer increments it; the
  /// counter shape (rather than a boolean) makes repeated requests
  /// distinguishable.
  final int lockRequest;

  /// Whether a vault already exists on this device (returning user).
  final bool hasVault;

  /// Vault entries for the shell. Defaults to sample preview data.
  final List<VaultEntry>? entries;

  /// Share grants for the shell. Defaults to sample preview data.
  final List<ShareGrant>? shares;

  /// Audit events for the shell. Defaults to sample preview data.
  final List<AuditLogEntry>? events;

  /// Grants addressed to this user, for the Received tab.
  final List<ShareGrant> incomingShares;

  /// Whether the sharing backend is configured. Defaults to false so
  /// the preview is honest: share screens surface the
  /// not-configured state until real wiring lands.
  final bool backendConfigured;

  /// Initial settings values for the shell's Settings tab.
  final BitLockSettingsData initialSettings;

  /// Observer notified when settings change in the shell.
  final void Function(BitLockSettingsData data)? onSettingsChanged;

  /// Deletes decrypted viewing temp files; forwarded to the
  /// settings tab's clear action. When null, the action reports
  /// zero, as in the UI preview (which never writes temp files).
  final Future<int> Function()? onClearTempFiles;

  /// A share link delivered by deep link, waiting to be routed to
  /// the Received tab. Held (not dropped) while the flow is still
  /// at splash, onboarding, or unlock.
  final String? shareLink;

  /// Called once the shell has routed [shareLink] to the Received
  /// tab, so the holder can clear it.
  final VoidCallback? onShareLinkConsumed;

  /// A share package file delivered by another app, waiting to be
  /// routed to the Received tab. Held (not dropped) while the flow
  /// is still at splash, onboarding, or unlock.
  final String? sharePackagePath;

  /// Called once the shell has routed [sharePackagePath] to the
  /// Received tab, so the holder can clear it.
  final VoidCallback? onSharePackageConsumed;

  /// Revokes a share grant. Supplied by the production wiring;
  /// when null, the preview default reports success only when
  /// [backendConfigured] is set, matching the old stub behaviour.
  final Future<bool> Function(ShareGrant grant)? onRevokeShare;

  /// Copies the link for a share grant. Supplied by the production
  /// wiring; when null, copying does nothing, as in the preview.
  final void Function(ShareGrant grant)? onCopyShareLink;

  /// Lets the user pick a received share package file, returning
  /// its path (or null when cancelled). Supplied by the production
  /// wiring; when null, the Received tab offers link redemption
  /// only, as in the preview.
  final Future<String?> Function()? onPickSharePackage;

  /// Redeems a share package file with a link/passcode credential.
  /// Supplied by the production wiring together with
  /// [onPickSharePackage]; when null, package redemption is not
  /// offered.
  final Future<RedeemResult> Function(
    String link,
    String? passcode,
    String packagePath,
  )? onRedeemPackage;

  /// Whether this build carries cloud configuration; forwarded to
  /// the shell's Settings and Received tabs.
  final bool cloudConfigured;

  /// Cloud backup action for the Settings tab; see
  /// [SettingsScreen.onCloudBackUp].
  final Future<String> Function()? onCloudBackUp;

  /// Cloud restore action for the Settings tab.
  final Future<String> Function()? onCloudRestore;

  /// Cloud backup listing for the Settings tab.
  final Future<List<CloudObjectInfo>> Function()? onCloudListBackups;

  /// Cloud connection check for the Settings tab; see
  /// [SettingsScreen.onCloudConnect].
  final Future<CloudConnectResult> Function()? onCloudConnect;

  /// Fetches a share package by cloud share code for the Received
  /// tab; null when the cloud relay is not wired.
  final Future<CloudShareFetch?> Function(String code)? onFetchCloudShare;

  @override
  State<BitLockRoot> createState() => _BitLockRootState();
}

class _BitLockRootState extends State<BitLockRoot> {
  _RootStage _stage = _RootStage.splash;
  bool _hasVault = false;

  @override
  void initState() {
    super.initState();
    _hasVault = widget.hasVault;
  }

  @override
  void didUpdateWidget(BitLockRoot oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The production wiring learns whether a vault exists
    // asynchronously; adopt the answer while the flow is still at the
    // splash or onboarding stage.
    if (widget.hasVault != oldWidget.hasVault &&
        (_stage == _RootStage.splash || _stage == _RootStage.onboarding)) {
      _hasVault = widget.hasVault;
    }
    // Auto-lock: an external lock request while the shell is
    // showing locks exactly like the Lock action.
    if (widget.lockRequest != oldWidget.lockRequest &&
        _stage == _RootStage.shell) {
      _lock();
    }
  }

  Future<bool> _createVault(String password) async {
    final Future<bool> Function(String)? create = widget.onCreateVault;
    // UI-preview default: accepts any non-empty password. Real wiring
    // replaces this via the constructor — see the class doc.
    final bool ok =
        create != null ? await create(password) : password.isNotEmpty;
    if (ok && mounted) {
      setState(() {
        _hasVault = true;
        _stage = _RootStage.shell;
      });
    }
    return ok;
  }

  Future<bool> _unlockVault(String password) async {
    final Future<bool> Function(String)? unlock = widget.onUnlockVault;
    // UI-preview default: accepts any non-empty password. Real wiring
    // replaces this via the constructor — see the class doc.
    final bool ok =
        unlock != null ? await unlock(password) : password.isNotEmpty;
    if (ok && mounted) {
      setState(() {
        _stage = _RootStage.shell;
      });
    }
    return ok;
  }

  Future<bool> _biometricUnlock() async {
    final Future<bool> Function()? biometric = widget.onBiometricUnlock;
    if (biometric == null) {
      return false;
    }
    final bool ok = await biometric();
    if (ok && mounted) {
      setState(() {
        _stage = _RootStage.shell;
      });
    }
    return ok;
  }

  void _lock() {
    widget.onLockVault?.call();
    setState(() {
      _stage = _RootStage.unlock;
    });
  }

  @override
  Widget build(BuildContext context) {
    switch (_stage) {
      case _RootStage.splash:
        return SplashScreen(
          onDone: () {
            setState(() {
              _stage = _hasVault ? _RootStage.unlock : _RootStage.onboarding;
            });
          },
        );
      case _RootStage.onboarding:
        return OnboardingScreen(
          onGetStarted: () {
            setState(() {
              _stage = _RootStage.createVault;
            });
          },
          onAlreadyHaveVault: () {
            setState(() {
              _hasVault = true;
              _stage = _RootStage.unlock;
            });
          },
        );
      case _RootStage.createVault:
        return CreateVaultScreen(onCreate: _createVault);
      case _RootStage.unlock:
        return UnlockVaultScreen(
          onUnlock: _unlockVault,
          onBiometricUnlock:
              widget.onBiometricUnlock == null ? null : _biometricUnlock,
        );
      case _RootStage.shell:
        return BitLockShell(
          entries: widget.entries ?? sampleVaultEntries(),
          shares: widget.shares ?? sampleShareGrants(),
          events: widget.events ?? _sampleEvents(),
          incomingShares: widget.incomingShares,
          backendConfigured: widget.backendConfigured,
          initialSettings: widget.initialSettings,
          onSettingsChanged: widget.onSettingsChanged,
          onBiometricToggle: widget.onBiometricToggle,
          onChangePassword: widget.onChangePassword,
          onClearTempFiles: widget.onClearTempFiles,
          shareLink: widget.shareLink,
          onShareLinkConsumed: widget.onShareLinkConsumed,
          sharePackagePath: widget.sharePackagePath,
          onSharePackageConsumed: widget.onSharePackageConsumed,
          onLock: _lock,
          onOpenEntry: (VaultEntry entry) {
            widget.onOpenEntry?.call(context, entry);
          },
          onAddFile: () {
            widget.onAddFile?.call(context);
          },
          onRevokeShare:
              widget.onRevokeShare ?? (_) async => widget.backendConfigured,
          onCopyShareLink: widget.onCopyShareLink ?? (_) {},
          onRedeem: (_, __) async => widget.backendConfigured
              ? RedeemResult.invalid
              : RedeemResult.backendUnavailable,
          onPickSharePackage: widget.onPickSharePackage,
          onRedeemPackage: widget.onRedeemPackage,
          cloudConfigured: widget.cloudConfigured,
          onCloudConnect: widget.onCloudConnect,
          onCloudBackUp: widget.onCloudBackUp,
          onCloudRestore: widget.onCloudRestore,
          onCloudListBackups: widget.onCloudListBackups,
          onFetchCloudShare: widget.onFetchCloudShare,
        );
    }
  }

  /// Preview-only audit events for the dashboard and settings links.
  static List<AuditLogEntry> _sampleEvents() => <AuditLogEntry>[
        AuditLogEntry(
          at: DateTime(2026, 10, 26, 9, 30),
          event: 'File viewed',
          detail: 'land-records.pdf',
        ),
        AuditLogEntry(
          at: DateTime(2026, 10, 26, 9, 12),
          event: 'Vault opened',
          detail: '',
        ),
        AuditLogEntry(
          at: DateTime(2026, 10, 25, 18, 3),
          event: 'Share created',
          detail: 'land-records.pdf',
        ),
      ];
}

/// The unlocked app: a [NavigationBar] switching between Dashboard,
/// Vault, Shared, Received, and Settings.
///
/// This shell is deliberately pragmatic: it holds the selected tab
/// and the settings values, and forwards data and callbacks to the
/// feature screens. The Dashboard's navigation callbacks switch tabs
/// here instead of pushing routes.
class BitLockShell extends StatefulWidget {
  /// Creates the tabbed shell.
  const BitLockShell({
    required this.entries,
    required this.shares,
    required this.events,
    required this.onLock,
    required this.onOpenEntry,
    required this.onAddFile,
    required this.onRevokeShare,
    required this.onCopyShareLink,
    required this.onRedeem,
    this.incomingShares = const <ShareGrant>[],
    this.backendConfigured = true,
    this.statusLabel,
    this.initialSettings = const BitLockSettingsData(),
    this.onSettingsChanged,
    this.onBiometricToggle,
    this.onChangePassword,
    this.onClearTempFiles,
    this.shareLink,
    this.onShareLinkConsumed,
    this.sharePackagePath,
    this.onSharePackageConsumed,
    this.onPickSharePackage,
    this.onRedeemPackage,
    this.cloudConfigured = false,
    this.onCloudConnect,
    this.onCloudBackUp,
    this.onCloudRestore,
    this.onCloudListBackups,
    this.onFetchCloudShare,
    super.key,
  });

  /// Vault entries shown on the Dashboard and Vault tabs.
  final List<VaultEntry> entries;

  /// Share grants shown on the Dashboard and Shared tab.
  final List<ShareGrant> shares;

  /// Audit events shown on the Dashboard.
  final List<AuditLogEntry> events;

  /// Called when the user locks the vault from any tab.
  final VoidCallback onLock;

  /// Called when a vault entry is opened.
  final ValueChanged<VaultEntry> onOpenEntry;

  /// Called when the user adds/imports a file.
  final VoidCallback onAddFile;

  /// Revokes a grant; `true` only when the revocation was recorded.
  final Future<bool> Function(ShareGrant grant) onRevokeShare;

  /// Copies the link for a grant.
  final void Function(ShareGrant grant) onCopyShareLink;

  /// Redeems a received share link against the backend.
  final Future<RedeemResult> Function(String link, String? passcode) onRedeem;

  /// Grants addressed to this user, for the Received tab.
  final List<ShareGrant> incomingShares;

  /// Whether the sharing backend is configured.
  final bool backendConfigured;

  /// Factual dashboard status line. Defaults to the dashboard's own
  /// default when null.
  final String? statusLabel;

  /// Initial settings values for the Settings tab.
  final BitLockSettingsData initialSettings;

  /// Optional observer notified when settings change.
  final void Function(BitLockSettingsData data)? onSettingsChanged;

  /// Enrols/disables biometric unlock; forwarded to Settings.
  final Future<bool> Function(bool enable)? onBiometricToggle;

  /// Changes the vault password; forwarded to Settings.
  final Future<bool> Function(String current, String next)? onChangePassword;

  /// Deletes decrypted viewing temp files and returns the count.
  /// When null, the settings clear action reports zero.
  final Future<int> Function()? onClearTempFiles;

  /// A share link delivered by deep link: when it appears, the
  /// shell switches to the Received tab and the link prefills the
  /// redeem field. Routing never redeems by itself.
  final String? shareLink;

  /// Called once [shareLink] has been routed, so the holder can
  /// clear it.
  final VoidCallback? onShareLinkConsumed;

  /// A share package file delivered by another app: when it
  /// appears, the shell switches to the Received tab and the
  /// package is preselected. Routing never redeems by itself.
  final String? sharePackagePath;

  /// Called once [sharePackagePath] has been routed, so the
  /// holder can clear it.
  final VoidCallback? onSharePackageConsumed;

  /// Lets the user pick a received share package file; forwarded
  /// to the Received tab. Null in the UI preview.
  final Future<String?> Function()? onPickSharePackage;

  /// Redeems a share package file; forwarded to the Received tab.
  /// Null in the UI preview.
  final Future<RedeemResult> Function(
    String link,
    String? passcode,
    String packagePath,
  )? onRedeemPackage;

  /// Whether this build carries cloud configuration.
  final bool cloudConfigured;

  /// Cloud backup action for the Settings tab.
  final Future<String> Function()? onCloudBackUp;

  /// Cloud restore action for the Settings tab.
  final Future<String> Function()? onCloudRestore;

  /// Cloud backup listing for the Settings tab.
  final Future<List<CloudObjectInfo>> Function()? onCloudListBackups;

  /// Cloud connection check for the Settings tab; see
  /// [SettingsScreen.onCloudConnect].
  final Future<CloudConnectResult> Function()? onCloudConnect;

  /// Fetches a share package by cloud share code; forwarded to
  /// the Received tab.
  final Future<CloudShareFetch?> Function(String code)? onFetchCloudShare;

  @override
  State<BitLockShell> createState() => _BitLockShellState();
}

class _BitLockShellState extends State<BitLockShell> {
  int _index = 0;
  late BitLockSettingsData _settings;
  String? _routedShareLink;
  String? _routedSharePackagePath;

  @override
  void initState() {
    super.initState();
    _settings = widget.initialSettings;
    _routeShareLink();
    _routeSharePackage();
  }

  @override
  void didUpdateWidget(BitLockShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    _routeShareLink();
    _routeSharePackage();
  }

  /// Routes a newly arrived share link to the Received tab, once
  /// per distinct link. The consumed callback is deferred to after
  /// the frame: it typically clears state in an ancestor, which
  /// must not happen during this widget's mount or update.
  void _routeShareLink() {
    final String? link = widget.shareLink;
    if (link != null && link != _routedShareLink) {
      _routedShareLink = link;
      _index = 3;
      final VoidCallback? consumed = widget.onShareLinkConsumed;
      if (consumed != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => consumed());
      }
    }
  }

  /// Routes a newly arrived share package file to the Received
  /// tab, once per distinct path — the mirror of
  /// [_routeShareLink] for files handed over by other apps.
  void _routeSharePackage() {
    final String? path = widget.sharePackagePath;
    if (path != null && path != _routedSharePackagePath) {
      _routedSharePackagePath = path;
      _index = 3;
      final VoidCallback? consumed = widget.onSharePackageConsumed;
      if (consumed != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => consumed());
      }
    }
  }

  void _goTo(int index) {
    setState(() {
      _index = index;
    });
  }

  String get _storageLabel {
    final int bytes = widget.entries.fold<int>(
      0,
      (int sum, VaultEntry e) => sum + e.sizeBytes,
    );
    if (bytes < 1024) {
      return '$bytes B used by vault ciphertext';
    }
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB used by vault ciphertext';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB used by '
        'vault ciphertext';
  }

  void _copyLink(ShareGrant grant) {
    widget.onCopyShareLink(grant);
  }

  @override
  Widget build(BuildContext context) {
    final List<Widget> tabs = <Widget>[
      DashboardScreen(
        entries: widget.entries,
        shares: widget.shares,
        recentEvents: widget.events,
        statusLabel: widget.statusLabel ??
            'Vault unlocked · files stored encrypted on this device',
        onImport: widget.onAddFile,
        onOpenVault: () => _goTo(1),
        onOpenShared: () => _goTo(2),
        onOpenReceived: () => _goTo(3),
        onOpenSettings: () => _goTo(4),
        onOpenEntry: widget.onOpenEntry,
      ),
      VaultHomeScreen(
        entries: widget.entries,
        onOpenEntry: widget.onOpenEntry,
        onAddFile: widget.onAddFile,
        onLock: widget.onLock,
      ),
      ShareManagementScreen(
        shares: widget.shares,
        onRevoke: widget.onRevokeShare,
        onCopyLink: (ShareGrant grant) => _copyLink(grant),
        backendConfigured: widget.backendConfigured,
      ),
      ReceivedFilesScreen(
        onRedeem: widget.onRedeem,
        incomingShares: widget.incomingShares,
        initialLink: widget.shareLink,
        initialPackagePath: widget.sharePackagePath,
        onPickSharePackage: widget.onPickSharePackage,
        onRedeemPackage: widget.onRedeemPackage,
        onFetchCloudShare: widget.onFetchCloudShare,
      ),
      _SettingsTab(
        initial: _settings,
        storageUsedLabel: _storageLabel,
        onChanged: (BitLockSettingsData data) {
          setState(() {
            _settings = data;
          });
          widget.onSettingsChanged?.call(data);
        },
        onBiometricToggle: widget.onBiometricToggle,
        onChangePassword: widget.onChangePassword,
        onClearTempFiles: widget.onClearTempFiles,
        onLock: widget.onLock,
        shares: widget.shares,
        events: widget.events,
        onRevokeShare: widget.onRevokeShare,
        onCopyShareLink: widget.onCopyShareLink,
        backendConfigured: widget.backendConfigured,
        cloudConfigured: widget.cloudConfigured,
        onCloudConnect: widget.onCloudConnect,
        onCloudBackUp: widget.onCloudBackUp,
        onCloudRestore: widget.onCloudRestore,
        onCloudListBackups: widget.onCloudListBackups,
      ),
    ];
    return Scaffold(
      body: IndexedStack(index: _index, children: tabs),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _index,
        onDestinationSelected: _goTo,
        destinations: const <NavigationDestination>[
          NavigationDestination(
            icon: Icon(Icons.dashboard_outlined),
            selectedIcon: Icon(Icons.dashboard),
            label: 'Dashboard',
          ),
          NavigationDestination(
            icon: Icon(Icons.folder_outlined),
            selectedIcon: Icon(Icons.folder),
            label: 'Vault',
          ),
          NavigationDestination(
            icon: Icon(Icons.share_outlined),
            selectedIcon: Icon(Icons.share),
            label: 'Shared',
          ),
          NavigationDestination(
            icon: Icon(Icons.download_outlined),
            selectedIcon: Icon(Icons.download),
            label: 'Received',
          ),
          NavigationDestination(
            icon: Icon(Icons.settings_outlined),
            selectedIcon: Icon(Icons.settings),
            label: 'Settings',
          ),
        ],
      ),
    );
  }
}

/// Settings tab: the settings screen plus a lock action, with its
/// "manage shares" and "security activity" rows pushing the real
/// screens.
class _SettingsTab extends StatelessWidget {
  /// Creates the settings tab.
  const _SettingsTab({
    required this.initial,
    required this.storageUsedLabel,
    required this.onChanged,
    required this.onLock,
    required this.shares,
    required this.events,
    required this.onRevokeShare,
    required this.onCopyShareLink,
    required this.backendConfigured,
    this.onBiometricToggle,
    this.onChangePassword,
    this.onClearTempFiles,
    this.cloudConfigured = false,
    this.onCloudConnect,
    this.onCloudBackUp,
    this.onCloudRestore,
    this.onCloudListBackups,
  });

  /// Initial settings values.
  final BitLockSettingsData initial;

  /// Storage label for the settings screen.
  final String storageUsedLabel;

  /// Called when settings change.
  final void Function(BitLockSettingsData data) onChanged;

  /// Enrols/disables biometric unlock.
  final Future<bool> Function(bool enable)? onBiometricToggle;

  /// Changes the vault password.
  final Future<bool> Function(String current, String next)? onChangePassword;

  /// Called when the user taps Lock vault.
  final VoidCallback onLock;

  /// Grants for the pushed share-management screen.
  final List<ShareGrant> shares;

  /// Events for the pushed audit-log screen.
  final List<AuditLogEntry> events;

  /// Revoke callback for the pushed share-management screen.
  final Future<bool> Function(ShareGrant grant) onRevokeShare;

  /// Copy-link callback for the pushed share-management screen.
  final void Function(ShareGrant grant) onCopyShareLink;

  /// Whether the sharing backend is configured.
  final bool backendConfigured;

  /// Deletes decrypted viewing temp files; null in the UI preview,
  /// where no temp store exists and the action honestly reports
  /// zero.
  final Future<int> Function()? onClearTempFiles;

  /// Whether this build carries cloud configuration.
  final bool cloudConfigured;

  /// Cloud backup action, forwarded to the settings screen.
  final Future<String> Function()? onCloudBackUp;

  /// Cloud restore action, forwarded to the settings screen.
  final Future<String> Function()? onCloudRestore;

  /// Cloud backup listing, forwarded to the settings screen.
  final Future<List<CloudObjectInfo>> Function()? onCloudListBackups;

  /// Cloud connection check, forwarded to the settings screen.
  final Future<CloudConnectResult> Function()? onCloudConnect;

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: <Widget>[
        SettingsScreen(
          initial: initial,
          onChanged: onChanged,
          storageUsedLabel: storageUsedLabel,
          onBiometricToggle: onBiometricToggle,
          onChangePassword: onChangePassword,
          onClearTempFiles: onClearTempFiles ?? () async => 0,
          cloudConfigured: cloudConfigured,
          onCloudConnect: onCloudConnect,
          onCloudBackUp: onCloudBackUp,
          onCloudRestore: onCloudRestore,
          onCloudListBackups: onCloudListBackups,
          onOpenAuditLog: () {
            Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (BuildContext context) =>
                    AuditLogScreen(entries: events),
              ),
            );
          },
          onOpenShareManagement: () {
            Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (BuildContext context) => ShareManagementScreen(
                  shares: shares,
                  onRevoke: onRevokeShare,
                  onCopyLink: onCopyShareLink,
                  backendConfigured: backendConfigured,
                ),
              ),
            );
          },
        ),
        Positioned(
          right: 16,
          bottom: 16,
          child: FloatingActionButton.extended(
            heroTag: 'lockVaultFab',
            onPressed: onLock,
            icon: const Icon(Icons.lock_outline),
            label: const Text('Lock'),
          ),
        ),
      ],
    );
  }
}

/// Copies [text] to the clipboard — small helper kept here so share
/// screens in the shell share one implementation.
Future<void> copyToClipboard(String text) async {
  await Clipboard.setData(ClipboardData(text: text));
}

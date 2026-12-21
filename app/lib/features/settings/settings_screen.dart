import 'dart:async';

import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../data/remote/cloud_service.dart';
import '../../widgets/bitlock_widgets.dart';

/// Persisted security and preference values edited by [SettingsScreen].
///
/// Holds no secrets: no passwords, keys, or tokens ever belong in
/// settings storage.
class BitLockSettingsData {
  /// Creates settings data.
  const BitLockSettingsData({
    this.autoLockMinutes = 5,
    this.biometricUnlock = false,
    this.notificationsEnabled = true,
    this.darkTheme = true,
    this.cloudEnabled = false,
  });

  /// Minutes of inactivity before the vault locks itself.
  ///
  /// Zero means lock immediately when the app leaves the foreground.
  final int autoLockMinutes;

  /// Whether biometric unlock is enrolled. The toggle only flips
  /// after the Keystore enrolment really happened (or the key and
  /// blob were really deleted); see
  /// [SettingsScreen.onBiometricToggle].
  final bool biometricUnlock;

  /// Whether non-sensitive notifications are enabled.
  final bool notificationsEnabled;

  /// Whether the dark theme is used.
  final bool darkTheme;

  /// Whether the zero-knowledge cloud features (vault backup and
  /// the share relay) are enabled. Off by default: nothing leaves
  /// the device until the user turns this on, and even then only
  /// ciphertext does (DECISIONS #16).
  final bool cloudEnabled;

  /// Returns a copy with the given fields replaced.
  BitLockSettingsData copyWith({
    int? autoLockMinutes,
    bool? biometricUnlock,
    bool? notificationsEnabled,
    bool? darkTheme,
    bool? cloudEnabled,
  }) {
    return BitLockSettingsData(
      autoLockMinutes: autoLockMinutes ?? this.autoLockMinutes,
      biometricUnlock: biometricUnlock ?? this.biometricUnlock,
      notificationsEnabled:
          notificationsEnabled ?? this.notificationsEnabled,
      darkTheme: darkTheme ?? this.darkTheme,
      cloudEnabled: cloudEnabled ?? this.cloudEnabled,
    );
  }
}

/// Settings: app lock, biometric unlock, theme, notifications,
/// storage, temporary-file cleanup, and links into share management
/// and the security activity log.
///
/// Every control updates local state and reports the new value
/// through [onChanged]; the caller persists it. Nothing on this
/// screen displays keys, passwords, or tokens.
class SettingsScreen extends StatefulWidget {
  /// Creates the settings screen.
  const SettingsScreen({
    required this.initial,
    required this.onChanged,
    required this.storageUsedLabel,
    required this.onClearTempFiles,
    required this.onOpenAuditLog,
    required this.onOpenShareManagement,
    this.appVersion,
    this.onBiometricToggle,
    this.onChangePassword,
    this.cloudConfigured = false,
    this.onCloudConnect,
    this.onCloudBackUp,
    this.onCloudRestore,
    this.onCloudListBackups,
    super.key,
  });

  /// Settings values to start from.
  final BitLockSettingsData initial;

  /// Called with the full updated settings after every change.
  final void Function(BitLockSettingsData data) onChanged;

  /// Factual storage-usage label computed by the caller.
  final String storageUsedLabel;

  /// Deletes eligible temporary files and returns how many were
  /// cleared.
  final Future<int> Function() onClearTempFiles;

  /// Opens the security activity (audit log) screen.
  final VoidCallback onOpenAuditLog;

  /// Opens share-link management.
  final VoidCallback onOpenShareManagement;

  /// App version shown in the About section. When null (the app
  /// itself), the real package version is read at runtime via
  /// package_info_plus, so About can never drift from pubspec.
  /// Tests and previews may pass an explicit label.
  final String? appVersion;

  /// Enrols (true) or disables (false) biometric unlock through
  /// the Android Keystore. The toggle flips only when this
  /// returns true. Null in the UI preview, where the toggle is
  /// shown disabled rather than pretending.
  final Future<bool> Function(bool enable)? onBiometricToggle;

  /// Changes the vault password (current, new). Null in the UI
  /// preview, where the row is hidden.
  final Future<bool> Function(String current, String next)? onChangePassword;

  /// Whether this build carries cloud configuration (the
  /// SUPABASE_URL / SUPABASE_ANON_KEY dart-defines). When false,
  /// the Cloud backup section says exactly that and offers no
  /// cloud actions.
  final bool cloudConfigured;

  /// Establishes the cloud session and reports the checked
  /// connection status. Called when the user turns cloud on and
  /// when this screen opens with cloud already on, so the status
  /// line under the switch is a live fact, not the switch's own
  /// position (DECISIONS #18). Null when not wired (UI preview).
  final Future<CloudConnectResult> Function()? onCloudConnect;

  /// Uploads the vault's encrypted containers as-is and returns a
  /// user-facing result message. Null when cloud actions are not
  /// wired (UI preview).
  final Future<String> Function()? onCloudBackUp;

  /// Downloads the cloud backup and makes it this device's vault,
  /// returning a user-facing result message.
  final Future<String> Function()? onCloudRestore;

  /// Lists this account's backed-up containers (opaque id, size,
  /// date only — the same fields the server holds).
  final Future<List<CloudObjectInfo>> Function()? onCloudListBackups;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late BitLockSettingsData _data;
  bool _clearing = false;
  bool _biometricBusy = false;
  String? _cloudBusy;
  bool _cloudConnecting = false;
  CloudConnectResult? _cloudConnectResult;
  String? _packageVersion;

  static const List<int> _autoLockOptions = <int>[0, 1, 5, 15, 30];

  @override
  void initState() {
    super.initState();
    _data = widget.initial;
    if (widget.appVersion == null) {
      unawaited(_loadPackageVersion());
    }
    // Cloud already on when the screen opens: check the connection
    // now, so the status line reflects the server, not the switch.
    if (widget.cloudConfigured && _data.cloudEnabled) {
      unawaited(_connectCloud());
    }
  }

  /// Reads the real package version for the About section.
  Future<void> _loadPackageVersion() async {
    try {
      final PackageInfo info = await PackageInfo.fromPlatform();
      if (!mounted) {
        return;
      }
      setState(() {
        _packageVersion = info.buildNumber.isEmpty
            ? info.version
            : '${info.version}+${info.buildNumber}';
      });
    } on Exception {
      // No platform package info (tests/preview): About shows a
      // dash rather than a stale hardcoded version.
      if (mounted) {
        setState(() {
          _packageVersion = '—';
        });
      }
    }
  }

  /// Runs the wired connection check and renders its outcome.
  Future<void> _connectCloud() async {
    final connect = widget.onCloudConnect;
    if (connect == null || _cloudConnecting) {
      return;
    }
    setState(() {
      _cloudConnecting = true;
    });
    final result = await connect();
    if (!mounted) {
      return;
    }
    setState(() {
      _cloudConnecting = false;
      _cloudConnectResult = result;
    });
  }

  void _update(BitLockSettingsData next) {
    setState(() {
      _data = next;
    });
    widget.onChanged(next);
  }

  /// Biometric toggle: the switch flips only after enrolment /
  /// disable really happened in the Keystore layer. Turning it on
  /// names the threat delta first — any enrolled biometric opens
  /// the vault, and it replaces the password rather than adding
  /// to it.
  Future<void> _toggleBiometric(bool value) async {
    final toggle = widget.onBiometricToggle;
    if (toggle == null || _biometricBusy) {
      return;
    }
    if (value) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (BuildContext dialogContext) {
          return AlertDialog(
            title: const Text('Turn on biometric unlock?'),
            content: const Text(
              'Any fingerprint or face enrolled on this phone will '
              'be able to open your vault, instead of your '
              'password — not in addition to it. Your password '
              'still works and is never stored. If you add or '
              'remove a fingerprint later, biometric unlock turns '
              'itself off and asks for your password.',
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('Cancel'),
              ),
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: const Text('Turn on'),
              ),
            ],
          );
        },
      );
      if (confirmed != true || !mounted) {
        return;
      }
    }
    setState(() {
      _biometricBusy = true;
    });
    final ok = await toggle(value);
    if (!mounted) {
      return;
    }
    setState(() {
      _biometricBusy = false;
    });
    if (ok) {
      _update(_data.copyWith(biometricUnlock: value));
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            value
                ? 'Biometric unlock could not be turned on. '
                    'Check that a fingerprint or face is enrolled '
                    'on this phone.'
                : 'Biometric unlock could not be turned off.',
          ),
        ),
      );
    }
  }

  /// Change-password dialog. The re-wrap itself is the store's
  /// atomic manifest swap; this only collects and confirms.
  Future<void> _changePassword() async {
    final change = widget.onChangePassword;
    if (change == null) {
      return;
    }
    final currentController = TextEditingController();
    final nextController = TextEditingController();
    final confirmController = TextEditingController();
    final submitted = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) {
        return AlertDialog(
          title: const Text('Change vault password'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              TextField(
                controller: currentController,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                decoration: const InputDecoration(
                  labelText: 'Current password',
                ),
              ),
              TextField(
                controller: nextController,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                decoration: const InputDecoration(
                  labelText: 'New password',
                ),
              ),
              TextField(
                controller: confirmController,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                decoration: const InputDecoration(
                  labelText: 'Confirm new password',
                ),
              ),
            ],
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Change'),
            ),
          ],
        );
      },
    );
    if (submitted != true || !mounted) {
      return;
    }
    if (nextController.text.isEmpty ||
        nextController.text != confirmController.text) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('The new passwords do not match.'),
        ),
      );
      return;
    }
    final ok = await change(currentController.text, nextController.text);
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? 'Vault password changed.'
              : 'The current password did not match, so nothing '
                  'was changed.',
        ),
      ),
    );
  }

  static String _autoLockLabel(int minutes) {
    if (minutes == 0) {
      return 'Immediately';
    }
    if (minutes == 1) {
      return '1 minute';
    }
    return '$minutes minutes';
  }

  Future<void> _clearTempFiles() async {
    if (_clearing) {
      return;
    }
    setState(() {
      _clearing = true;
    });
    final int cleared = await widget.onClearTempFiles();
    if (!mounted) {
      return;
    }
    setState(() {
      _clearing = false;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Cleared $cleared temporary files')),
    );
  }

  Future<void> _runCloudBackup() async {
    final action = widget.onCloudBackUp;
    if (action == null || _cloudBusy != null) {
      return;
    }
    setState(() {
      _cloudBusy = 'backup';
    });
    final String message = await action();
    if (!mounted) {
      return;
    }
    setState(() {
      _cloudBusy = null;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  Future<void> _runCloudRestore() async {
    final action = widget.onCloudRestore;
    if (action == null || _cloudBusy != null) {
      return;
    }
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) {
        return AlertDialog(
          title: const Text('Restore cloud backup?'),
          content: const Text(
            'The vault on this device will be replaced by the '
            'cloud backup. The current vault is kept on this '
            'device in a "vault-replaced" folder — nothing is '
            'deleted. You will need the backup vault\u2019s '
            'password to unlock it.',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Restore'),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) {
      return;
    }
    setState(() {
      _cloudBusy = 'restore';
    });
    final String message = await action();
    if (!mounted) {
      return;
    }
    setState(() {
      _cloudBusy = null;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  Future<void> _showCloudBackups() async {
    final action = widget.onCloudListBackups;
    if (action == null || _cloudBusy != null) {
      return;
    }
    setState(() {
      _cloudBusy = 'list';
    });
    List<CloudObjectInfo>? backups;
    String? failure;
    try {
      backups = await action();
    } on Object catch (e) {
      failure = e.toString();
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _cloudBusy = null;
    });
    await showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) {
        return AlertDialog(
          title: const Text('Cloud backups'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                if (failure != null)
                  Text(failure)
                else if (backups == null || backups.isEmpty)
                  const Text('No cloud backup found for this install.')
                else
                  for (final CloudObjectInfo backup in backups)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(
                        '${backup.label ?? backup.id}\n'
                        '${backup.sizeBytes} bytes · '
                        '${backup.createdAt.toLocal()}',
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('Close'),
            ),
          ],
        );
      },
    );
  }

  Widget _cloudBusyTrailing(String action) {
    return _cloudBusy == action
        ? const SizedBox(
            height: 20,
            width: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        : const Icon(Icons.chevron_right);
  }

  /// The live cloud connection status, rendered from the last
  /// [CloudService.connect] outcome: connecting, connected (with
  /// the anonymous account's short id), or the exact failure with
  /// a retry. Shown only while cloud is on and a check is wired.
  Widget _cloudStatusTile() {
    if (_cloudConnecting) {
      return const ListTile(
        leading: SizedBox(
          height: 20,
          width: 20,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
        title: Text('Cloud connection'),
        subtitle: Text('Connecting…'),
      );
    }
    final result = _cloudConnectResult;
    if (result == null) {
      return ListTile(
        leading: const Icon(Icons.cloud_outlined),
        title: const Text('Cloud connection'),
        subtitle: const Text('Not checked yet.'),
        trailing: TextButton(
          onPressed: _connectCloud,
          child: const Text('Check'),
        ),
      );
    }
    return switch (result.state) {
      CloudConnectionState.connected => ListTile(
          leading: const Icon(Icons.check_circle_outline),
          title: const Text('Cloud connection'),
          subtitle: Text(
            'Connected — anonymous account '
            '${result.userId!.substring(0, 8)}… Backups and share '
            'uploads can reach the server.',
          ),
        ),
      CloudConnectionState.failed => ListTile(
          leading: const Icon(Icons.error_outline),
          title: const Text('Cloud connection'),
          subtitle: Text(result.message!),
          trailing: TextButton(
            onPressed: _connectCloud,
            child: const Text('Retry'),
          ),
        ),
      CloudConnectionState.notConfigured => const ListTile(
          leading: Icon(Icons.cloud_off_outlined),
          title: Text('Cloud connection'),
          subtitle: Text('Cloud is not configured in this build.'),
        ),
    };
  }

  List<Widget> _cloudSection() {
    if (!widget.cloudConfigured) {
      return <Widget>[
        const ListTile(
          leading: Icon(Icons.cloud_off_outlined),
          title: Text('Cloud backup'),
          subtitle: Text('Cloud is not configured in this build.'),
        ),
      ];
    }
    return <Widget>[
      SwitchListTile(
        secondary: const Icon(Icons.cloud_outlined),
        title: const Text('Cloud backup & share relay'),
        value: _data.cloudEnabled,
        onChanged: (bool value) {
          _update(_data.copyWith(cloudEnabled: value));
          if (value) {
            // Turning cloud on establishes the session right away
            // and shows the checked result — the switch alone never
            // proved the server was reachable (DECISIONS #18).
            unawaited(_connectCloud());
          }
        },
      ),
      if (_data.cloudEnabled && widget.onCloudConnect != null)
        _cloudStatusTile(),
      if (_data.cloudEnabled) ...<Widget>[
        ListTile(
          leading: const Icon(Icons.cloud_upload_outlined),
          title: const Text('Back up now'),
          trailing: _cloudBusy == 'backup'
              ? const SizedBox(
                  height: 20,
                  width: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : null,
          onTap: _cloudBusy == null && widget.onCloudBackUp != null
              ? _runCloudBackup
              : null,
        ),
        ListTile(
          leading: const Icon(Icons.cloud_done_outlined),
          title: const Text('View backups'),
          trailing: _cloudBusyTrailing('list'),
          onTap: _cloudBusy == null && widget.onCloudListBackups != null
              ? _showCloudBackups
              : null,
        ),
        ListTile(
          leading: const Icon(Icons.cloud_download_outlined),
          title: const Text('Restore from backup'),
          trailing: _cloudBusyTrailing('restore'),
          onTap: _cloudBusy == null && widget.onCloudRestore != null
              ? _runCloudRestore
              : null,
        ),
      ],
    ];
  }

  Future<void> _showPrivacy() async {
    await showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) {
        return AlertDialog(
          title: const Text('Privacy & security'),
          content: const SingleChildScrollView(
            child: Text(
              'How BitLock handles your files:\n\n'
              '• Files are encrypted on this device with per-file '
              'keys wrapped by your vault key. Your password (or, '
              'if you turn it on, your fingerprint) unlocks that '
              'vault key — either one, not both together. Your '
              'password itself is never stored.\n\n'
              '• The sharing backend stores ciphertext only — it '
              'never receives your password or plaintext file keys, '
              'and share tokens are stored as hashes.\n\n'
              '• View-only sharing means BitLock provides no download '
              'action and controlled viewing blocks supported capture '
              'paths (FLAG_SECURE). It cannot stop an external camera '
              'or a compromised device.\n\n'
              '• Revoking or expiring a link stops future access '
              'through BitLock. It cannot take back a plaintext copy '
              'a recipient already exported.\n\n'
              '• Diagnostic exports never include passwords, keys, '
              'tokens, or file contents.',
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('Close'),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
        children: <Widget>[
          const SectionHeader(title: 'Security'),
          ListTile(
            leading: const Icon(Icons.timer_outlined),
            title: const Text('Auto-lock after'),
            trailing: DropdownButton<int>(
              value: _data.autoLockMinutes,
              items: <DropdownMenuItem<int>>[
                for (final int minutes in _autoLockOptions)
                  DropdownMenuItem<int>(
                    value: minutes,
                    child: Text(_autoLockLabel(minutes)),
                  ),
              ],
              onChanged: (int? value) {
                if (value != null) {
                  _update(_data.copyWith(autoLockMinutes: value));
                }
              },
            ),
          ),
          SwitchListTile(
            secondary: const Icon(Icons.fingerprint),
            title: const Text('Biometric unlock'),
            subtitle: const Text(
              'Open the vault with your fingerprint instead of '
              'your password',
            ),
            value: _data.biometricUnlock,
            onChanged: widget.onBiometricToggle == null || _biometricBusy
                ? null
                : _toggleBiometric,
          ),
          if (widget.onChangePassword != null)
            ListTile(
              leading: const Icon(Icons.key_outlined),
              title: const Text('Change vault password'),
              trailing: const Icon(Icons.chevron_right),
              onTap: _changePassword,
            ),
          const Divider(),
          const SectionHeader(title: 'Preferences'),
          SwitchListTile(
            secondary: const Icon(Icons.notifications_outlined),
            title: const Text('Notifications'),
            value: _data.notificationsEnabled,
            onChanged: (bool value) {
              _update(_data.copyWith(notificationsEnabled: value));
            },
          ),
          SwitchListTile(
            secondary: const Icon(Icons.dark_mode_outlined),
            title: const Text('Dark theme'),
            value: _data.darkTheme,
            onChanged: (bool value) {
              _update(_data.copyWith(darkTheme: value));
            },
          ),
          const Divider(),
          const SectionHeader(title: 'Storage'),
          ListTile(
            leading: const Icon(Icons.storage_outlined),
            title: const Text('Storage used'),
            subtitle: Text(widget.storageUsedLabel),
          ),
          ListTile(
            leading: const Icon(Icons.cleaning_services_outlined),
            title: const Text('Clear temporary files'),
            trailing: _clearing
                ? const SizedBox(
                    height: 20,
                    width: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : null,
            onTap: _clearing ? null : _clearTempFiles,
          ),
          const Divider(),
          const SectionHeader(title: 'Cloud backup'),
          ..._cloudSection(),
          const Divider(),
          const SectionHeader(title: 'Sharing & activity'),
          ListTile(
            leading: const Icon(Icons.link_outlined),
            title: const Text('Manage share links'),
            trailing: const Icon(Icons.chevron_right),
            onTap: widget.onOpenShareManagement,
          ),
          ListTile(
            leading: const Icon(Icons.receipt_long_outlined),
            title: const Text('Security activity'),
            trailing: const Icon(Icons.chevron_right),
            onTap: widget.onOpenAuditLog,
          ),
          const Divider(),
          const SectionHeader(title: 'About'),
          ListTile(
            leading: const Icon(Icons.info_outline),
            title: const Text('Version'),
            subtitle: Text(widget.appVersion ?? _packageVersion ?? '…'),
          ),
          ListTile(
            leading: const Icon(Icons.privacy_tip_outlined),
            title: const Text('Privacy & security'),
            trailing: const Icon(Icons.chevron_right),
            onTap: _showPrivacy,
          ),
        ],
      ),
    );
  }
}

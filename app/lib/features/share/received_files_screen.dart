import 'package:flutter/material.dart';

import '../../app/share_link.dart';
import '../../data/remote/cloud_service.dart';
import '../../theme/bitlock_theme.dart';
import '../../widgets/bitlock_widgets.dart';
import 'share_models.dart';

/// Outcome of a redemption attempt.
///
/// Redemption is decided on this device: the package is decrypted
/// locally with the supplied credential, and when this device
/// holds the grant record (always true on the owner's device) its
/// expiry, revocation, and access limit are checked first. The
/// client never treats a local guess as access — a wrong
/// credential fails the package's own authentication.
enum RedeemResult {
  /// The package decrypted and the file was imported.
  success('Access granted. The file was decrypted on this device '
      'and added to your vault.'),

  /// The grant passed its expiry time.
  expired('This share has expired. Ask the sender for a new share.'),

  /// The owner revoked the grant.
  revoked('This share was revoked by its owner.'),

  /// The grant reached its access limit.
  exhausted('This share has no accesses left.'),

  /// The link or package is not recognised.
  invalid('This link or package is invalid or no longer exists.'),

  /// The passcode or token did not authenticate the package.
  authFailed('That passcode was not accepted. Check it and try again.'),

  /// Sharing is not available in this build/session.
  backendUnavailable('Sharing is not available here yet.');

  /// Creates a redeem result with its user-facing [message].
  const RedeemResult(this.message);

  /// User-facing explanation of this outcome.
  final String message;
}

/// Recipient side: pick the share package file you received,
/// paste its share link (or type the passcode the sender gave
/// you), and redeem it — decryption happens on this device and
/// the file is imported into your vault.
///
/// The link format is validated locally first (cheap syntax check
/// only — it proves nothing about authorization). [onRedeem]
/// handles link-only redemption where a caller supports it;
/// [onRedeemPackage] redeems an actual package file when
/// [onPickSharePackage] is also supplied.
class ReceivedFilesScreen extends StatefulWidget {
  /// Creates the received-files screen.
  const ReceivedFilesScreen({
    required this.onRedeem,
    this.incomingShares = const <ShareGrant>[],
    this.initialLink,
    this.initialPackagePath,
    this.onPickSharePackage,
    this.onRedeemPackage,
    this.onFetchCloudShare,
    super.key,
  });

  /// Redeems a link (with an optional passcode).
  final Future<RedeemResult> Function(String link, String? passcode) onRedeem;

  /// Files shared with this user, as recorded on this device.
  final List<ShareGrant> incomingShares;

  /// A share link delivered by a deep link, used to prefill the link
  /// field. Prefilling never redeems by itself: the user still taps
  /// Redeem and the credential still has to authenticate the
  /// package.
  final String? initialLink;

  /// A share package file delivered by another app (the recipient
  /// opened a `.bitlock` attachment with BitLock), used to preselect
  /// the package. Preselecting never redeems by itself: the user
  /// still enters the code or passcode and taps Redeem.
  final String? initialPackagePath;

  /// Lets the user pick a received share package file, returning
  /// its path or null when cancelled. When null, no package picker
  /// is shown (link-only preview behaviour).
  final Future<String?> Function()? onPickSharePackage;

  /// Redeems a picked package file with the link/passcode
  /// credential. Supplied together with [onPickSharePackage].
  final Future<RedeemResult> Function(
    String link,
    String? passcode,
    String packagePath,
  )? onRedeemPackage;

  /// Fetches a share package from the cloud relay by share code,
  /// returning the downloaded package and its relay credential, or
  /// null when the fetch failed or the cloud is unavailable. When
  /// null, no fetch action is shown and the local package flow is
  /// unchanged.
  final Future<CloudShareFetch?> Function(String code)? onFetchCloudShare;

  @override
  State<ReceivedFilesScreen> createState() => _ReceivedFilesScreenState();
}

class _ReceivedFilesScreenState extends State<ReceivedFilesScreen> {
  final TextEditingController _linkController = TextEditingController();
  final TextEditingController _passcodeController = TextEditingController();
  final TextEditingController _codeController = TextEditingController();
  bool _busy = false;
  bool _fetching = false;
  bool _showPasscode = false;
  String? _formatError;
  String? _fetchError;
  String? _fetchNote;
  RedeemResult? _result;
  String? _appliedInitialLink;
  String? _appliedInitialPackagePath;
  String? _packagePath;

  @override
  void initState() {
    super.initState();
    _applyInitialLink();
    _applyInitialPackagePath();
  }

  @override
  void didUpdateWidget(ReceivedFilesScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    _applyInitialLink();
    _applyInitialPackagePath();
  }

  /// Prefills the link field when a new deep-link value arrives.
  /// Each distinct link is applied once, so a rebuild cannot erase
  /// edits the user made after the prefill.
  void _applyInitialLink() {
    final String? link = widget.initialLink;
    if (link != null && link != _appliedInitialLink) {
      _appliedInitialLink = link;
      _linkController.text = link;
    }
  }

  /// Preselects the package when a new incoming file arrives.
  /// Each distinct path is applied once, mirroring the link
  /// prefill, so a rebuild cannot undo a package the user picked
  /// afterwards.
  void _applyInitialPackagePath() {
    final String? path = widget.initialPackagePath;
    if (path != null && path != _appliedInitialPackagePath) {
      _appliedInitialPackagePath = path;
      _packagePath = path;
    }
  }

  @override
  void dispose() {
    _linkController.dispose();
    _passcodeController.dispose();
    _codeController.dispose();
    super.dispose();
  }

  /// Local syntax check only: a `bitlock://share/<token>` deep
  /// link, the https share landing URL, or a bare share code —
  /// the shapes [ShareLinks] recognises. Authorization is never
  /// inferred from this check — the credential still has to
  /// authenticate the package at redemption.
  static bool _looksLikeShareLink(String raw) =>
      ShareLinks.acceptsInput(raw);

  Future<void> _pickPackage() async {
    final Future<String?> Function()? pick = widget.onPickSharePackage;
    if (pick == null || _busy) {
      return;
    }
    final String? path = await pick();
    if (!mounted || path == null) {
      return;
    }
    setState(() {
      _packagePath = path;
      _formatError = null;
    });
  }

  /// Fetches the package for the pasted share code. On success the
  /// downloaded package becomes the selected package and the link
  /// field is prefilled with the code's credential, so the normal
  /// Redeem flow finishes the job — for a passcode share the user
  /// still types the passcode, which overrides the prefilled
  /// credential at redemption.
  Future<void> _fetchCloudShare() async {
    final fetch = widget.onFetchCloudShare;
    if (fetch == null || _fetching || _busy) {
      return;
    }
    final String code = _codeController.text.trim();
    if (code.isEmpty) {
      setState(() {
        _fetchError = 'Paste the share code the sender gave you.';
        _fetchNote = null;
      });
      return;
    }
    setState(() {
      _fetching = true;
      _fetchError = null;
      _fetchNote = null;
    });
    final CloudShareFetch? fetched = await fetch(code);
    if (!mounted) {
      return;
    }
    setState(() {
      _fetching = false;
      if (fetched == null) {
        _fetchError = 'That share code did not fetch a package. It '
            'may have expired or been revoked — or cloud is turned '
            'off in Settings.';
      } else {
        _packagePath = fetched.file.path;
        _linkController.text = 'bitlock://share/${fetched.credential}';
        _formatError = null;
        _fetchNote = 'Package downloaded. Tap Redeem link to open '
            'it — and type the passcode if the sender set one.';
      }
    });
  }

  Future<void> _redeem() async {
    if (_busy) {
      return;
    }
    final String link = _linkController.text.trim();
    if (!_looksLikeShareLink(link)) {
      setState(() {
        _formatError = 'This does not look like a BitLock share link.';
        _result = null;
      });
      return;
    }
    final Future<RedeemResult> Function(String, String?, String)?
        redeemPackage = widget.onRedeemPackage;
    final String? packagePath = _packagePath;
    if (redeemPackage != null && packagePath == null) {
      setState(() {
        _formatError = 'Choose the share package file you received first.';
        _result = null;
      });
      return;
    }
    setState(() {
      _busy = true;
      _formatError = null;
      _result = null;
    });
    final String passcode = _passcodeController.text;
    final String? passcodeOrNull = passcode.isEmpty ? null : passcode;
    final RedeemResult result = redeemPackage != null
        ? await redeemPackage(link, passcodeOrNull, packagePath!)
        : await widget.onRedeem(link, passcodeOrNull);
    if (!mounted) {
      return;
    }
    setState(() {
      _busy = false;
      _result = result;
    });
  }

  @override
  Widget build(BuildContext context) {
    final RedeemResult? result = _result;
    return Scaffold(
      appBar: AppBar(title: const Text('Received files')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          const Text(
            'Open a file someone shared with you: choose the share '
            'package file you received (or open the .bitlock '
            'attachment with BitLock and it lands here), then enter '
            'its passcode — or paste the share link or code when '
            'the sender set no passcode. The package is decrypted '
            'on this device and imported into your vault.',
          ),
          if (widget.onPickSharePackage != null) ...<Widget>[
            const SizedBox(height: 16),
            OutlinedButton.icon(
              onPressed: _busy ? null : _pickPackage,
              icon: const Icon(Icons.folder_open_outlined),
              label: Text(
                _packagePath == null
                    ? 'Choose share package file'
                    : 'Share package chosen',
              ),
            ),
            if (_packagePath != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  _packagePath!.split('/').last,
                  style: const TextStyle(fontSize: 12),
                ),
              ),
          ],
          if (widget.onFetchCloudShare != null) ...<Widget>[
            const SizedBox(height: 20),
            const SectionHeader(title: 'Or fetch with a share code'),
            const SizedBox(height: 8),
            const Text(
              'If the sender uploaded the package instead of sending '
              'the file, paste the share code they gave you. Only '
              'the encrypted package is downloaded.',
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _codeController,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: 'Share code',
                errorText: _fetchError,
              ),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: _fetching ? null : _fetchCloudShare,
              icon: const Icon(Icons.cloud_download_outlined),
              label: Text(_fetching ? 'Fetching…' : 'Fetch package'),
            ),
            if (_fetchNote != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  _fetchNote!,
                  style: const TextStyle(fontSize: 12),
                ),
              ),
          ],
          const SizedBox(height: 16),
          TextField(
            controller: _linkController,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: 'Share link or code',
              hintText: 'bitlock://share/… or the share code',
              errorText: _formatError,
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _passcodeController,
            obscureText: !_showPasscode,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: 'Passcode (if the sender set one)',
              suffixIcon: IconButton(
                icon: Icon(
                  _showPasscode
                      ? Icons.visibility_off_outlined
                      : Icons.visibility_outlined,
                ),
                tooltip: _showPasscode ? 'Hide passcode' : 'Show passcode',
                onPressed: () {
                  setState(() {
                    _showPasscode = !_showPasscode;
                  });
                },
              ),
            ),
          ),
          const SizedBox(height: 16),
          BitLockPrimaryButton(
            label: 'Redeem link',
            busy: _busy,
            onPressed: _redeem,
          ),
          if (result != null) ...<Widget>[
            const SizedBox(height: 20),
            _ResultCard(result: result),
          ],
          if (widget.incomingShares.isNotEmpty) ...<Widget>[
            const SizedBox(height: 24),
            const SectionHeader(title: 'Shared with you'),
            const SizedBox(height: 4),
            for (final ShareGrant grant in widget.incomingShares)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.insert_drive_file_outlined),
                title: Text(grant.fileName),
                subtitle: Text(
                  '${grant.statusLabel} · ${grant.expiryLabel} · '
                  '${grant.permissionLabel}',
                ),
                trailing: StatusChip(
                  label: grant.statusLabel,
                  color: grant.isActive
                      ? BitLockColors.success
                      : BitLockColors.textSecondary,
                ),
              ),
          ],
        ],
      ),
    );
  }
}

/// Result card for one redemption attempt, styled per outcome.
class _ResultCard extends StatelessWidget {
  /// Creates a result card.
  const _ResultCard({required this.result});

  /// The outcome to present.
  final RedeemResult result;

  @override
  Widget build(BuildContext context) {
    final bool ok = result == RedeemResult.success;
    final Color color = ok ? BitLockColors.success : BitLockColors.error;
    final IconData icon = ok
        ? Icons.check_circle_outline
        : result == RedeemResult.backendUnavailable
            ? Icons.cloud_off_outlined
            : Icons.error_outline;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Icon(icon, color: color, size: 28),
            const SizedBox(width: 12),
            Expanded(child: Text(result.message)),
          ],
        ),
      ),
    );
  }
}

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/share_link.dart';
import '../../theme/bitlock_theme.dart';
import '../../widgets/bitlock_widgets.dart';
import 'share_models.dart';

/// Expiry presets offered when creating a share.
enum _ExpiryChoice {
  /// Expires one hour after creation.
  oneHour,

  /// Expires 24 hours after creation.
  oneDay,

  /// Expires seven days after creation.
  sevenDays,

  /// No expiry; only allowed with an extra confirmation, because a
  /// share without expiry keeps working until it is revoked, and
  /// revocation cannot take back packages already sent.
  noExpiry,
}

/// Owner-side share creation: pick permission, expiry, access limit,
/// and an optional passcode, then create the share.
///
/// [onCreate] performs the real work — prepare the encrypted share
/// package, record the grant on this device, return the share link.
/// It returns null on any failure, and this screen then shows an
/// error. A link is shown only when [onCreate] returns one; this
/// screen never invents a link locally.
class CreateShareScreen extends StatefulWidget {
  /// Creates the share-creation screen.
  const CreateShareScreen({
    required this.fileName,
    required this.onCreate,
    this.onUploadForRecipient,
    this.onSendPackageFile,
    super.key,
  });

  /// Display name of the file being shared.
  final String fileName;

  /// Creates the share package and grant record and returns its
  /// share link, or null when creation failed.
  final Future<String?> Function(ShareDraft draft) onCreate;

  /// Uploads the just-created package to the cloud relay and
  /// returns the outcome: the share code the recipient fetches
  /// with, or the specific reason the upload failed. When null,
  /// no upload action is offered — the local hand-off flow is
  /// unchanged.
  final Future<ShareUploadResult> Function()? onUploadForRecipient;

  /// Sends the just-created encrypted package file through the
  /// platform share sheet (WhatsApp, Telegram, …) as a document
  /// attachment. Returns null on success or a plain-language
  /// error to show. When null, no send-file action is offered.
  final Future<String?> Function()? onSendPackageFile;

  @override
  State<CreateShareScreen> createState() => _CreateShareScreenState();
}

class _CreateShareScreenState extends State<CreateShareScreen> {
  final TextEditingController _passcodeController = TextEditingController();
  SharePermission _permission = SharePermission.viewOnly;
  _ExpiryChoice _expiry = _ExpiryChoice.oneDay;
  bool _oneTime = false;
  int _accessLimit = 5;
  bool _noExpiryConfirmed = false;
  bool _showPasscode = false;
  bool _busy = false;
  String? _createdLink;
  String? _errorText;
  bool _uploading = false;
  String? _cloudCode;
  String? _cloudError;
  bool _sendingFile = false;
  String? _fileError;

  @override
  void dispose() {
    _passcodeController.dispose();
    super.dispose();
  }

  bool get _needsNoExpiryConfirm => _expiry == _ExpiryChoice.noExpiry;

  bool get _canCreate =>
      !_busy &&
      _createdLink == null &&
      (!_needsNoExpiryConfirm || _noExpiryConfirmed);

  DateTime? _expiresAt() {
    final DateTime now = DateTime.now();
    switch (_expiry) {
      case _ExpiryChoice.oneHour:
        return now.add(const Duration(hours: 1));
      case _ExpiryChoice.oneDay:
        return now.add(const Duration(hours: 24));
      case _ExpiryChoice.sevenDays:
        return now.add(const Duration(days: 7));
      case _ExpiryChoice.noExpiry:
        return null;
    }
  }

  Future<void> _create() async {
    if (!_canCreate) {
      return;
    }
    setState(() {
      _busy = true;
      _errorText = null;
    });
    final String passcode = _passcodeController.text;
    final ShareDraft draft = ShareDraft(
      permission: _permission,
      expiresAt: _expiresAt(),
      accessLimit: _oneTime ? 1 : _accessLimit,
      passcode: passcode.isEmpty ? null : passcode,
    );
    final String? link = await widget.onCreate(draft);
    if (!mounted) {
      return;
    }
    setState(() {
      _busy = false;
      if (link == null) {
        _errorText = 'Share could not be created.';
      } else {
        _createdLink = link;
      }
    });
  }

  /// The value the created link carries (token or grant id), used
  /// to build the share message and the https link. Null only when
  /// the link has an unexpected shape, in which case the raw link
  /// is shown as before.
  String? get _createdValue {
    final String? link = _createdLink;
    return link == null ? null : ShareLinks.valueFrom(link);
  }

  Future<void> _copyLink() async {
    final String? value = _createdValue;
    if (value == null) {
      return;
    }
    await Clipboard.setData(
      ClipboardData(text: ShareLinks.webLink(value)),
    );
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Share link copied')),
    );
  }

  Future<void> _copyShareMessage() async {
    final String? value = _createdValue;
    if (value == null) {
      return;
    }
    await Clipboard.setData(
      ClipboardData(text: ShareLinks.shareMessage(value)),
    );
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Share message copied')),
    );
  }

  Future<void> _sendPackageFile() async {
    final send = widget.onSendPackageFile;
    if (send == null || _sendingFile) {
      return;
    }
    setState(() {
      _sendingFile = true;
      _fileError = null;
    });
    final String? error = await send();
    if (!mounted) {
      return;
    }
    setState(() {
      _sendingFile = false;
      _fileError = error;
    });
  }

  Future<void> _uploadForRecipient() async {
    final upload = widget.onUploadForRecipient;
    if (upload == null || _uploading || _cloudCode != null) {
      return;
    }
    setState(() {
      _uploading = true;
      _cloudError = null;
    });
    final ShareUploadResult result = await upload();
    if (!mounted) {
      return;
    }
    setState(() {
      _uploading = false;
      _cloudCode = result.code;
      _cloudError = result.error;
    });
  }

  Future<void> _copyCloudCode() async {
    final String? code = _cloudCode;
    if (code == null) {
      return;
    }
    await Clipboard.setData(ClipboardData(text: code));
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Share code copied')),
    );
  }

  Future<void> _copyCloudMessage() async {
    final String? code = _cloudCode;
    if (code == null) {
      return;
    }
    await Clipboard.setData(
      ClipboardData(text: ShareLinks.cloudShareMessage(code)),
    );
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Share message copied')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final String? link = _createdLink;
    return Scaffold(
      appBar: AppBar(title: const Text('Create share')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          Text(
            'Share "${widget.fileName}"',
            style: const TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 4),
          const Text(
            'The file is shared as an encrypted package. Opening it '
            'needs the package file plus the passcode — or the share '
            'link itself when no passcode is set. Send the package '
            'file to the recipient, and the passcode or link '
            'separately.',
          ),
          const SizedBox(height: 20),
          const SectionHeader(title: 'Permission'),
          _PermissionTile(
            title: 'View only',
            subtitle: 'The recipient can view the file inside BitLock. '
                'BitLock provides no download or export action in '
                'view-only mode, and controlled viewing blocks '
                'supported capture paths — it cannot stop someone '
                'photographing the screen.',
            selected: _permission == SharePermission.viewOnly,
            onTap: () {
              setState(() {
                _permission = SharePermission.viewOnly;
              });
            },
          ),
          _PermissionTile(
            title: 'View + export',
            subtitle: 'The recipient can view the file and export the '
                'original bytes. Exported copies are no longer '
                'protected by BitLock.',
            selected: _permission == SharePermission.viewAndExport,
            onTap: () {
              setState(() {
                _permission = SharePermission.viewAndExport;
              });
            },
          ),
          const SizedBox(height: 16),
          const SectionHeader(title: 'Expiry'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: <Widget>[
              ChoiceChip(
                label: const Text('1 hour'),
                selected: _expiry == _ExpiryChoice.oneHour,
                onSelected: (_) {
                  setState(() {
                    _expiry = _ExpiryChoice.oneHour;
                  });
                },
              ),
              ChoiceChip(
                label: const Text('24 hours'),
                selected: _expiry == _ExpiryChoice.oneDay,
                onSelected: (_) {
                  setState(() {
                    _expiry = _ExpiryChoice.oneDay;
                  });
                },
              ),
              ChoiceChip(
                label: const Text('7 days'),
                selected: _expiry == _ExpiryChoice.sevenDays,
                onSelected: (_) {
                  setState(() {
                    _expiry = _ExpiryChoice.sevenDays;
                  });
                },
              ),
              ChoiceChip(
                label: const Text('No expiry'),
                selected: _expiry == _ExpiryChoice.noExpiry,
                onSelected: (_) {
                  setState(() {
                    _expiry = _ExpiryChoice.noExpiry;
                  });
                },
              ),
            ],
          ),
          if (_needsNoExpiryConfirm)
            CheckboxListTile(
              value: _noExpiryConfirmed,
              onChanged: (bool? value) {
                setState(() {
                  _noExpiryConfirmed = value ?? false;
                });
              },
              controlAffinity: ListTileControlAffinity.leading,
              contentPadding: EdgeInsets.zero,
              title: const Text(
                'I understand this share keeps working until I '
                'revoke it, and revocation cannot take back packages '
                'I have already sent',
              ),
            ),
          const SizedBox(height: 8),
          SwitchListTile(
            value: _oneTime,
            onChanged: (bool value) {
              setState(() {
                _oneTime = value;
              });
            },
            contentPadding: EdgeInsets.zero,
            title: const Text('One-time access'),
            subtitle: const Text(
              'The grant stops working after one successful access, '
              'checked when the package is opened on a device that '
              'holds this share\u2019s record.',
            ),
          ),
          const SizedBox(height: 4),
          Row(
            children: <Widget>[
              const Expanded(child: Text('Access limit')),
              IconButton(
                icon: const Icon(Icons.remove_circle_outline),
                tooltip: 'Decrease access limit',
                onPressed: _oneTime || _accessLimit <= 1
                    ? null
                    : () {
                        setState(() {
                          _accessLimit -= 1;
                        });
                      },
              ),
              Text(
                _oneTime ? '1' : '$_accessLimit',
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              IconButton(
                icon: const Icon(Icons.add_circle_outline),
                tooltip: 'Increase access limit',
                onPressed: _oneTime || _accessLimit >= 100
                    ? null
                    : () {
                        setState(() {
                          _accessLimit += 1;
                        });
                      },
              ),
            ],
          ),
          if (_oneTime)
            const Text(
              'One-time access is on, so the limit is fixed at 1.',
              style: TextStyle(fontSize: 12),
            ),
          const SizedBox(height: 16),
          const SectionHeader(title: 'Passcode (optional)'),
          const SizedBox(height: 8),
          TextField(
            controller: _passcodeController,
            obscureText: !_showPasscode,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: 'Share passcode',
              helperText: 'The passcode is not stored in plaintext and is '
                  'never used as the file-encryption key.',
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
          if (_errorText != null) ...<Widget>[
            const SizedBox(height: 16),
            Text(
              _errorText!,
              style: TextStyle(
                color: Theme.of(context).colorScheme.error,
              ),
            ),
          ],
          const SizedBox(height: 20),
          if (link != null)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    const Row(
                      children: <Widget>[
                        Icon(
                          Icons.check_circle_outline,
                          color: BitLockColors.success,
                        ),
                        SizedBox(width: 8),
                        Text(
                          'Share created',
                          style: TextStyle(fontWeight: FontWeight.w700),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    if (_createdValue != null) ...<Widget>[
                      SelectableText(
                        ShareLinks.shareMessage(_createdValue!),
                      ),
                      const SizedBox(height: 8),
                      const Text(
                        'Send this message to the recipient. The '
                        'link opens a page that shows the code and '
                        'an "Open in BitLock" button; the code on '
                        'its own works too — the recipient pastes '
                        'it in BitLock → Received. When no passcode '
                        'is set, the code is itself the key: treat '
                        'the message like a secret.',
                        style: TextStyle(fontSize: 12),
                      ),
                    ] else
                      Text(link),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      children: <Widget>[
                        OutlinedButton.icon(
                          onPressed: _copyShareMessage,
                          icon: const Icon(Icons.copy_outlined),
                          label: const Text('Copy share message'),
                        ),
                        OutlinedButton.icon(
                          onPressed: _copyLink,
                          icon: const Icon(Icons.link_outlined),
                          label: const Text('Copy link'),
                        ),
                      ],
                    ),
                    if (widget.onSendPackageFile != null) ...<Widget>[
                      const SizedBox(height: 16),
                      const Divider(),
                      const SizedBox(height: 8),
                      const Text(
                        'The link is the key, not the file: the '
                        'recipient also needs the encrypted package. '
                        'Send it as a document attachment — it is '
                        'still encrypted, and opens only in BitLock '
                        'with the code or passcode.',
                        style: TextStyle(fontSize: 12),
                      ),
                      const SizedBox(height: 12),
                      OutlinedButton.icon(
                        onPressed: _sendingFile ? null : _sendPackageFile,
                        icon: const Icon(Icons.ios_share_outlined),
                        label: Text(
                          _sendingFile ? 'Preparing…' : 'Share file via…',
                        ),
                      ),
                      if (_fileError != null) ...<Widget>[
                        const SizedBox(height: 8),
                        Text(
                          _fileError!,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ],
                    if (widget.onUploadForRecipient != null) ...<Widget>[
                      const SizedBox(height: 16),
                      const Divider(),
                      const SizedBox(height: 8),
                      const Text(
                        'Or upload the encrypted package for the '
                        'recipient: they fetch it with a share code '
                        'instead of receiving the package file. The '
                        'cloud only ever holds the encrypted package '
                        '— never the file, a password, or a key.',
                        style: TextStyle(fontSize: 12),
                      ),
                      const SizedBox(height: 12),
                      if (_uploading) ...<Widget>[
                        const Row(
                          children: <Widget>[
                            SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                              ),
                            ),
                            SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                'Uploading the encrypted package… '
                                'the share code appears here when '
                                'the upload finishes. Until then '
                                'this share is not fetchable yet.',
                                style: TextStyle(fontSize: 12),
                              ),
                            ),
                          ],
                        ),
                      ] else if (_cloudCode != null) ...<Widget>[
                        const Row(
                          children: <Widget>[
                            Icon(
                              Icons.cloud_done_outlined,
                              color: BitLockColors.success,
                            ),
                            SizedBox(width: 8),
                            Text(
                              'Uploaded',
                              style: TextStyle(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        SelectableText(
                          _cloudCode!,
                          style: const TextStyle(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 8),
                        const Text(
                          'Give the recipient this share code. '
                          'They open BitLock → Received → "Fetch '
                          'with a share code" and paste it: the '
                          'package downloads, still encrypted, and '
                          'opens on their device. With no passcode '
                          'set, the code both fetches and opens '
                          'the package — treat it like the link. '
                          'With a passcode, the code only fetches; '
                          'the passcode still opens it.',
                          style: TextStyle(fontSize: 12),
                        ),
                        const SizedBox(height: 12),
                        Wrap(
                          spacing: 8,
                          children: <Widget>[
                            OutlinedButton.icon(
                              onPressed: _copyCloudMessage,
                              icon: const Icon(Icons.copy_outlined),
                              label: const Text('Copy share message'),
                            ),
                            OutlinedButton.icon(
                              onPressed: _copyCloudCode,
                              icon: const Icon(Icons.key_outlined),
                              label: const Text('Copy share code'),
                            ),
                          ],
                        ),
                      ] else ...<Widget>[
                        OutlinedButton.icon(
                          onPressed: _uploadForRecipient,
                          icon: const Icon(Icons.cloud_upload_outlined),
                          label: Text(
                            _cloudError == null
                                ? 'Upload for recipient'
                                : 'Try upload again',
                          ),
                        ),
                        if (_cloudError != null) ...<Widget>[
                          const SizedBox(height: 8),
                          Text(
                            _cloudError!,
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.error,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ],
                    ],
                  ],
                ),
              ),
            )
          else
            BitLockPrimaryButton(
              label: 'Create share link',
              busy: _busy,
              onPressed: _canCreate ? _create : null,
            ),
        ],
      ),
    );
  }
}

/// One selectable permission option.
class _PermissionTile extends StatelessWidget {
  /// Creates a permission option tile.
  const _PermissionTile({
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
  });

  /// Option title.
  final String title;

  /// Option explanation.
  final String subtitle;

  /// Whether this option is selected.
  final bool selected;

  /// Called when the tile is tapped.
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: ListTile(
        onTap: onTap,
        leading: Icon(
          selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
          color: selected ? BitLockColors.primaryLight : null,
        ),
        title: Text(title),
        subtitle: Text(subtitle),
        selected: selected,
      ),
    );
  }
}

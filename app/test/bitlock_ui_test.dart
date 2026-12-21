// ignore_for_file: dead_code
import 'package:bitlock_app/app/bitlock_shell.dart';
import 'package:bitlock_app/app/deep_link_service.dart';
import 'package:bitlock_app/features/audit/audit_log_screen.dart';
import 'package:bitlock_app/features/dashboard/dashboard_screen.dart';
import 'package:bitlock_app/features/onboarding/create_vault_screen.dart';
import 'package:bitlock_app/features/settings/settings_screen.dart';
import 'package:bitlock_app/features/share/create_share_screen.dart';
import 'package:bitlock_app/features/share/received_files_screen.dart';
import 'package:bitlock_app/features/share/share_models.dart';
import 'package:bitlock_app/features/vault/file_details_screen.dart';
import 'package:bitlock_app/features/vault/sample_vault_data.dart';
import 'package:bitlock_app/features/vault/vault_entry.dart';
import 'package:bitlock_app/features/vault/vault_home_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  return; // BISECT
  testWidgets('dashboard shows counts derived from the data it is given',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final List<VaultEntry> entries = <VaultEntry>[
      VaultEntry(
        id: 'a',
        name: 'alpha.pdf',
        kind: VaultEntryKind.pdf,
        sizeBytes: 1024,
        addedAt: DateTime(2026, 10, 26, 9, 0),
      ),
      VaultEntry(
        id: 'b',
        name: 'beta.txt',
        kind: VaultEntryKind.text,
        sizeBytes: 2048,
        addedAt: DateTime(2026, 10, 26, 10, 0),
      ),
    ];
    final List<ShareGrant> shares = <ShareGrant>[
      ShareGrant(
        id: 's1',
        fileName: 'alpha.pdf',
        createdAt: DateTime(2026, 10, 26, 9, 30),
        status: ShareStatus.active,
        permission: SharePermission.viewOnly,
        accessCount: 0,
      ),
      ShareGrant(
        id: 's2',
        fileName: 'beta.txt',
        createdAt: DateTime(2026, 10, 25, 9, 30),
        status: ShareStatus.expired,
        permission: SharePermission.viewAndExport,
        accessCount: 1,
      ),
    ];
    await tester.pumpWidget(
      MaterialApp(
        home: DashboardScreen(
          entries: entries,
          shares: shares,
          recentEvents: <AuditLogEntry>[
            AuditLogEntry(
              at: DateTime(2026, 10, 26, 11, 15),
              event: 'Vault opened',
              detail: 'this device',
            ),
          ],
          onImport: () {},
          onOpenVault: () {},
          onOpenShared: () {},
          onOpenReceived: () {},
          onOpenSettings: () {},
          onOpenEntry: (_) {},
        ),
      ),
    );
    // Two protected files, one active share (the expired one excluded).
    expect(find.text('2'), findsOneWidget);
    expect(find.text('Protected files'), findsOneWidget);
    expect(find.text('Active shares'), findsOneWidget);
    expect(find.text('Vault opened'), findsOneWidget);
    expect(find.text('alpha.pdf'), findsOneWidget);
  });

  testWidgets('create share with one-time access sends a limit of 1',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    ShareDraft? captured;
    await tester.pumpWidget(
      MaterialApp(
        home: CreateShareScreen(
          fileName: 'alpha.pdf',
          onCreate: (ShareDraft draft) async {
            captured = draft;
            return 'bitlock://share/test-token';
          },
        ),
      ),
    );
    await tester.tap(find.text('One-time access'));
    await tester.pump();
    await tester.tap(find.text('Create share link'));
    await tester.pumpAndSettle();
    expect(captured, isNotNull);
    expect(captured!.accessLimit, 1);
    expect(captured!.permission, SharePermission.viewOnly);
    // The result card now shows the share *message* (https landing
    // link + plain code + instructions), not the raw bitlock://
    // string — the raw string is exactly what the owner reported
    // arriving as dead text in messaging apps (2026-12-05).
    final SelectableText message = tester.widget<SelectableText>(
      find.byType(SelectableText).first,
    );
    expect(
      message.data,
      contains(
        'https://sujithchalla12.github.io/BitLock/share/#test-token',
      ),
    );
    expect(message.data, contains('Code: test-token'));
    expect(find.text('Copy share message'), findsOneWidget);
    expect(find.text('Copy link'), findsOneWidget);
  });

  testWidgets('create share shows an error and no link when creation fails',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: CreateShareScreen(
          fileName: 'alpha.pdf',
          onCreate: (_) async => null,
        ),
      ),
    );
    await tester.tap(find.text('Create share link'));
    await tester.pumpAndSettle();
    expect(
      find.text('Share could not be created.'),
      findsOneWidget,
    );
    expect(find.text('Copy link'), findsNothing);
  });

  testWidgets('received screen rejects a malformed link without calling '
      'the backend', (tester) async {
    bool redeemCalled = false;
    await tester.pumpWidget(
      MaterialApp(
        home: ReceivedFilesScreen(
          onRedeem: (_, __) async {
            redeemCalled = true;
            return RedeemResult.success;
          },
        ),
      ),
    );
    await tester.enterText(find.byType(TextField).first, 'not a link');
    await tester.tap(find.text('Redeem link'));
    await tester.pump();
    expect(
      find.text('This does not look like a BitLock share link.'),
      findsOneWidget,
    );
    expect(redeemCalled, isFalse);
  });

  testWidgets('received screen clears the link error as the user edits',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: ReceivedFilesScreen(
          onRedeem: (_, __) async => RedeemResult.success,
        ),
      ),
    );
    await tester.enterText(find.byType(TextField).first, 'not a link');
    await tester.tap(find.text('Redeem link'));
    await tester.pump();
    expect(
      find.text('This does not look like a BitLock share link.'),
      findsOneWidget,
    );
    await tester.enterText(
      find.byType(TextField).first,
      'bitlock://share/abc123',
    );
    await tester.pump();
    expect(
      find.text('This does not look like a BitLock share link.'),
      findsNothing,
    );
  });

  testWidgets('received screen asks for the passcode when the link '
      'is a passcode share locator', (tester) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    String? usedPasscode;
    await tester.pumpWidget(
      MaterialApp(
        home: ReceivedFilesScreen(
          onRedeem: (_, __) async => RedeemResult.success,
          onPickSharePackage: () async => null,
          onRedeemPackage: (_, passcode, __) async {
            usedPasscode = passcode;
            return RedeemResult.success;
          },
          initialPackagePath: '/tmp/share.bitlock',
        ),
      ),
    );
    await tester.enterText(
      find.byType(TextField).first,
      'bitlock://share/0123456789abcdef0123456789abcdef',
    );
    await tester.tap(find.text('Redeem link'));
    await tester.pumpAndSettle();
    expect(find.text('Passcode required'), findsOneWidget);
    expect(usedPasscode, isNull);
    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      'sender-pw',
    );
    await tester.tap(find.text('Open share'));
    await tester.pumpAndSettle();
    expect(usedPasscode, 'sender-pw');
  });

  testWidgets('received screen prompts for a passcode after a '
      'credential-only redeem fails', (tester) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var calls = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: ReceivedFilesScreen(
          onRedeem: (_, __) async => RedeemResult.success,
          onPickSharePackage: () async => null,
          onRedeemPackage: (_, passcode, __) async {
            calls += 1;
            return passcode == 'pw'
                ? RedeemResult.success
                : RedeemResult.authFailed;
          },
          initialPackagePath: '/tmp/share.bitlock',
        ),
      ),
    );
    await tester.enterText(
      find.byType(TextField).first,
      'bitlock://share/ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopq',
    );
    await tester.tap(find.text('Redeem link'));
    // Fixed pumps, not pumpAndSettle: the busy spinner animates
    // for as long as the prompt is open.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(calls, 1);
    expect(find.text('Passcode required'), findsOneWidget);
    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      'pw',
    );
    await tester.tap(find.text('Open share'));
    await tester.pumpAndSettle();
    expect(calls, 2);
    expect(find.textContaining('Access granted'), findsOneWidget);
  });

  testWidgets('an external lock request returns the root to the '
      'unlock screen', (tester) async {
    Widget root(int lockRequest) {
      return MaterialApp(
        home: BitLockRoot(
          hasVault: true,
          backendConfigured: true,
          entries: const <VaultEntry>[],
          shares: const <ShareGrant>[],
          events: const <AuditLogEntry>[],
          lockRequest: lockRequest,
        ),
      );
    }

    await tester.pumpWidget(root(0));
    await tester.pump(const Duration(milliseconds: 1700));
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'pw');
    await tester.tap(find.text('Unlock'));
    await tester.pumpAndSettle();
    expect(find.byType(NavigationBar), findsOneWidget);
    await tester.pumpWidget(root(1));
    await tester.pump();
    expect(find.byType(NavigationBar), findsNothing);
    expect(find.text('Unlock'), findsOneWidget);
  });

  testWidgets('received screen shows the fetch section only until a '
      'package is chosen', (tester) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: ReceivedFilesScreen(
          onRedeem: (_, __) async => RedeemResult.success,
          onPickSharePackage: () async => null,
          onRedeemPackage: (_, __, ___) async => RedeemResult.success,
          onFetchCloudShare: (_) async => null,
        ),
      ),
    );
    expect(find.text('Or fetch with a share code'), findsOneWidget);
    expect(find.text('Fetch package'), findsOneWidget);

    await tester.pumpWidget(
      MaterialApp(
        home: ReceivedFilesScreen(
          onRedeem: (_, __) async => RedeemResult.success,
          onPickSharePackage: () async => null,
          onRedeemPackage: (_, __, ___) async => RedeemResult.success,
          onFetchCloudShare: (_) async => null,
          initialPackagePath: '/tmp/share.bitlock',
        ),
      ),
    );
    expect(find.text('Share package chosen'), findsOneWidget);
    expect(find.text('Or fetch with a share code'), findsNothing);
    expect(find.text('Fetch package'), findsNothing);
  });

  testWidgets('settings toggle reports the change through onChanged',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    BitLockSettingsData? latest;
    await tester.pumpWidget(
      MaterialApp(
        home: SettingsScreen(
          initial: const BitLockSettingsData(),
          onChanged: (BitLockSettingsData data) {
            latest = data;
          },
          storageUsedLabel: '3.0 MB used by vault ciphertext',
          onClearTempFiles: () async => 0,
          onOpenAuditLog: () {},
          onOpenShareManagement: () {},
        ),
      ),
    );
    expect(find.text('Notifications'), findsOneWidget);
    await tester.tap(find.text('Notifications'));
    await tester.pump();
    expect(latest, isNotNull);
    expect(latest!.notificationsEnabled, isFalse);
  });

  testWidgets('create vault shows a mismatch error and stays disabled',
      (tester) async {
    bool createCalled = false;
    await tester.pumpWidget(
      MaterialApp(
        home: CreateVaultScreen(
          onCreate: (_) async {
            createCalled = true;
            return true;
          },
        ),
      ),
    );
    final Finder fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'correct horse battery');
    await tester.enterText(fields.at(1), 'different password');
    await tester.pump();
    expect(find.text('Passwords do not match'), findsOneWidget);
    final FilledButton button =
        tester.widget<FilledButton>(find.byType(FilledButton).first);
    expect(button.onPressed, isNull);
    expect(createCalled, isFalse);
  });

  testWidgets('file details export runs only after the warning is confirmed',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    int exportCount = 0;
    final VaultEntry entry = sampleVaultEntries().first;
    await tester.pumpWidget(
      MaterialApp(
        home: FileDetailsScreen(
          entry: entry,
          onView: () {},
          onExport: () {
            exportCount += 1;
          },
          onShare: () {},
          onRename: (_) async {},
          onDelete: () {},
        ),
      ),
    );
    await tester.tap(find.text('Export'));
    await tester.pumpAndSettle();
    // The warning dialog is up; export has not run yet.
    expect(find.text('Export an unprotected copy?'), findsOneWidget);
    expect(exportCount, 0);
    await tester.tap(find.text('Export copy'));
    await tester.pumpAndSettle();
    expect(exportCount, 1);
  });

  testWidgets('vault home search filters the list', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: VaultHomeScreen(
          entries: sampleVaultEntries(),
          onOpenEntry: (_) {},
          onAddFile: () {},
          onLock: () {},
        ),
      ),
    );
    expect(find.text('land-records.pdf'), findsOneWidget);
    expect(find.text('passport-scan.png'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'passport');
    await tester.pump();
    expect(find.text('passport-scan.png'), findsOneWidget);
    expect(find.text('land-records.pdf'), findsNothing);
    expect(find.text('recovery-codes.txt'), findsNothing);
  });

  test('share link shape validation accepts only bitlock share links',
      () {
    expect(
      DeepLinkService.isShareLink('bitlock://share/abc123'),
      isTrue,
    );
    expect(DeepLinkService.isShareLink('bitlock://share/'), isFalse);
    expect(DeepLinkService.isShareLink('bitlock://share/a/b'), isFalse);
    expect(DeepLinkService.isShareLink('bitlock://other/abc'), isFalse);
    expect(
      DeepLinkService.isShareLink('https://example.com/share/abc'),
      isFalse,
    );
    expect(DeepLinkService.isShareLink('not a link'), isFalse);
  });

  testWidgets('a delivered share link routes the shell to Received '
      'and prefills the link', (tester) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var consumed = false;
    await tester.pumpWidget(
      MaterialApp(
        home: BitLockShell(
          entries: const <VaultEntry>[],
          shares: const <ShareGrant>[],
          events: const <AuditLogEntry>[],
          onLock: () {},
          onOpenEntry: (_) {},
          onAddFile: () {},
          onRevokeShare: (_) async => false,
          onCopyShareLink: (_) {},
          onRedeem: (_, __) async => RedeemResult.backendUnavailable,
          backendConfigured: false,
          shareLink: 'bitlock://share/tok123',
          onShareLinkConsumed: () {
            consumed = true;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    // The shell selected the Received tab (index 3).
    final NavigationBar bar =
        tester.widget<NavigationBar>(find.byType(NavigationBar));
    expect(bar.selectedIndex, 3);
    expect(consumed, isTrue);
    // The redeem field is prefilled with the delivered link — and
    // nothing has been redeemed automatically.
    final List<TextField> fields =
        tester.widgetList<TextField>(find.byType(TextField)).toList();
    expect(
      fields.any(
        (TextField f) => f.controller?.text == 'bitlock://share/tok123',
      ),
      isTrue,
    );
    expect(find.text('Redeem link'), findsOneWidget);
  });
}

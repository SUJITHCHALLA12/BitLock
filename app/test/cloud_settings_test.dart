import 'dart:io';

import 'package:bitlock_app/data/local/settings_store.dart';
import 'package:bitlock_app/data/remote/cloud_service.dart';
import 'package:bitlock_app/features/settings/settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('settings persistence', () {
    late Directory temp;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('bitlock-settings-test-');
    });

    tearDown(() async {
      if (await temp.exists()) {
        await temp.delete(recursive: true);
      }
    });

    test('cloudEnabled round-trips through the store', () async {
      final store = SettingsStore(File('${temp.path}/settings.json'));
      await store.save(
        const BitLockSettingsData(cloudEnabled: true),
      );
      final loaded = await store.load();
      expect(loaded.cloudEnabled, isTrue);
      expect(loaded.autoLockMinutes, 5);
    });

    test('a settings file without the cloud key loads it disabled',
        () async {
      final file = File('${temp.path}/settings.json');
      await file.writeAsString(
        '{"autoLockMinutes": 15, "biometricUnlock": true, '
        '"notificationsEnabled": false, "darkTheme": false}',
      );
      final loaded = await SettingsStore(file).load();
      expect(loaded.cloudEnabled, isFalse);
      expect(loaded.autoLockMinutes, 15);
    });
  });

  group('settings cloud section', () {
    Widget buildScreen({
      required bool cloudConfigured,
      bool cloudEnabled = false,
      Future<CloudConnectResult> Function()? onCloudConnect,
    }) {
      return MaterialApp(
        home: SettingsScreen(
          initial: BitLockSettingsData(cloudEnabled: cloudEnabled),
          onChanged: (_) {},
          storageUsedLabel: '0 B used by vault ciphertext',
          onClearTempFiles: () async => 0,
          onOpenAuditLog: () {},
          onOpenShareManagement: () {},
          cloudConfigured: cloudConfigured,
          onCloudConnect: onCloudConnect,
          onCloudBackUp: () async => 'done',
          onCloudRestore: () async => 'done',
          onCloudListBackups: () async => const [],
        ),
      );
    }

    testWidgets('unconfigured build says so and offers no actions',
        (tester) async {
      await tester.pumpWidget(buildScreen(cloudConfigured: false));
      await tester.scrollUntilVisible(
        find.text('Cloud is not configured in this build.'),
        200,
      );
      expect(
        find.text('Cloud is not configured in this build.'),
        findsOneWidget,
      );
      expect(find.text('Back up now'), findsNothing);
    });

    testWidgets('configured build shows the enable switch; turning '
        'it on reveals the backup actions', (tester) async {
      await tester.pumpWidget(buildScreen(cloudConfigured: true));
      await tester.scrollUntilVisible(
        find.text('Cloud backup & share relay'),
        200,
      );
      expect(find.text('Back up now'), findsNothing);
      await tester.ensureVisible(find.text('Cloud backup & share relay'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cloud backup & share relay'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.text('Back up now'), 200);
      expect(find.text('Back up now'), findsOneWidget);
      expect(find.text('Restore from backup'), findsOneWidget);
    });

    testWidgets('turning cloud on connects and shows the checked '
        'status', (tester) async {
      var connectCalls = 0;
      await tester.pumpWidget(
        buildScreen(
          cloudConfigured: true,
          onCloudConnect: () async {
            connectCalls += 1;
            return const CloudConnectResult.connected(
              '12345678-9abc-def0-1234-56789abcdef0',
            );
          },
        ),
      );
      await tester.scrollUntilVisible(
        find.text('Cloud backup & share relay'),
        200,
      );
      await tester.ensureVisible(find.text('Cloud backup & share relay'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cloud backup & share relay'));
      await tester.pumpAndSettle();
      expect(connectCalls, 1);
      await tester.scrollUntilVisible(find.text('Cloud connection'), 200);
      expect(
        find.textContaining('Connected — anonymous account 12345678…'),
        findsOneWidget,
      );
    });

    testWidgets('a failed connection shows the exact error and a '
        'retry that can succeed', (tester) async {
      var attempts = 0;
      await tester.pumpWidget(
        buildScreen(
          cloudConfigured: true,
          onCloudConnect: () async {
            attempts += 1;
            if (attempts == 1) {
              return const CloudConnectResult.failed(
                'Anonymous sign-in was refused. It may not be '
                'enabled on the cloud project.',
              );
            }
            return const CloudConnectResult.connected(
              '12345678-9abc-def0-1234-56789abcdef0',
            );
          },
        ),
      );
      await tester.scrollUntilVisible(
        find.text('Cloud backup & share relay'),
        200,
      );
      await tester.ensureVisible(find.text('Cloud backup & share relay'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cloud backup & share relay'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.text('Retry'), 200);
      expect(
        find.textContaining('Anonymous sign-in was refused.'),
        findsOneWidget,
      );
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(attempts, 2);
      expect(
        find.textContaining('Connected — anonymous account 12345678…'),
        findsOneWidget,
      );
    });

    testWidgets('opening settings with cloud already on checks the '
        'connection without a tap', (tester) async {
      var connectCalls = 0;
      await tester.pumpWidget(
        buildScreen(
          cloudConfigured: true,
          cloudEnabled: true,
          onCloudConnect: () async {
            connectCalls += 1;
            return const CloudConnectResult.connected(
              '12345678-9abc-def0-1234-56789abcdef0',
            );
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(connectCalls, 1);
      await tester.scrollUntilVisible(find.text('Cloud connection'), 200);
      expect(
        find.textContaining('Connected — anonymous account 12345678…'),
        findsOneWidget,
      );
    });
  });
}

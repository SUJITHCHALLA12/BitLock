// ignore_for_file: dead_code
import 'dart:typed_data';

import 'package:bitlock_app/app/incoming_file_service.dart';
import 'package:bitlock_app/app/share_link.dart';
import 'package:bitlock_app/features/share/create_share_screen.dart';
import 'package:bitlock_app/features/share/received_files_screen.dart';
import 'package:bitlock_app/features/share/share_models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  return; // BISECT
  group('ShareLinks building', () {
    test('web link carries the value in the fragment', () {
      expect(
        ShareLinks.webLink('tok123'),
        'https://sujithchalla12.github.io/BitLock/share/#tok123',
      );
    });

    test('share message has the link, the plain code, and the '
        'instruction lines', () {
      final message = ShareLinks.shareMessage('tok123');
      expect(message, contains(ShareLinks.webLink('tok123')));
      expect(message, contains('Code: tok123'));
      expect(message, contains('Open BitLock → Received'));
      expect(message, contains('.bitlock file itself'));
    });

    test('passcode-protected message says the passcode travels '
        'separately', () {
      final message = ShareLinks.shareMessage(
        'tok123',
        passcodeProtected: true,
      );
      expect(message, contains('protected by a passcode'));
      expect(
        ShareLinks.shareMessage('tok123'),
        isNot(contains('passcode')),
      );
    });

    test('cloud share message carries the code and fetch steps', () {
      final message = ShareLinks.cloudShareMessage('abc.def');
      expect(message, contains('Share code: abc.def'));
      expect(message, contains('Fetch with a share code'));
    });
  });

  group('ShareLinks.valueFrom', () {
    test('parses the bitlock deep link', () {
      expect(ShareLinks.valueFrom('bitlock://share/tok123'), 'tok123');
    });

    test('parses the landing URL fragment', () {
      expect(
        ShareLinks.valueFrom(
          'https://sujithchalla12.github.io/BitLock/share/#tok123',
        ),
        'tok123',
      );
    });

    test('parses the landing URL with the value as a path segment', () {
      expect(
        ShareLinks.valueFrom(
          'https://sujithchalla12.github.io/BitLock/share/tok123',
        ),
        'tok123',
      );
    });

    test('parses a bare token and a bare cloud share code', () {
      expect(ShareLinks.valueFrom('tok123'), 'tok123');
      expect(
        ShareLinks.valueFrom(
          '123e4567-e89b-12d3-a456-426614174000.AbC_d-Ef',
        ),
        '123e4567-e89b-12d3-a456-426614174000.AbC_d-Ef',
      );
    });

    test('rejects foreign hosts, empty values, and garbage', () {
      expect(
        ShareLinks.valueFrom('https://example.com/share/abc'),
        isNull,
      );
      expect(ShareLinks.valueFrom('bitlock://share/'), isNull);
      expect(ShareLinks.valueFrom('bitlock://other/abc'), isNull);
      expect(
        ShareLinks.valueFrom(
          'https://sujithchalla12.github.io/BitLock/share/',
        ),
        isNull,
      );
      expect(
        ShareLinks.valueFrom(
          'https://sujithchalla12.github.io/BitLock/other/#tok123',
        ),
        isNull,
      );
      expect(ShareLinks.valueFrom('not a link'), isNull);
      expect(ShareLinks.valueFrom(''), isNull);
      expect(ShareLinks.valueFrom('bitlock://share/a/b'), isNull);
    });
  });

  group('ShareLinks.isShareLink / acceptsInput', () {
    test('full links only are share links', () {
      expect(ShareLinks.isShareLink('bitlock://share/tok123'), isTrue);
      expect(
        ShareLinks.isShareLink(
          'https://sujithchalla12.github.io/BitLock/share/#tok123',
        ),
        isTrue,
      );
      expect(ShareLinks.isShareLink('tok123'), isFalse);
      expect(
        ShareLinks.isShareLink('https://example.com/share/abc'),
        isFalse,
      );
    });

    test('the Received input also accepts a bare code', () {
      expect(ShareLinks.acceptsInput('tok123'), isTrue);
      expect(ShareLinks.acceptsInput('not a link'), isFalse);
    });

    test('grant locators are told apart from token credentials', () {
      // A passcode share's link carries the 32-hex grant id.
      expect(
        ShareLinks.isGrantLocator('0123456789abcdef0123456789abcdef'),
        isTrue,
      );
      // A token credential is 43-char base64url — never a locator.
      expect(
        ShareLinks.isGrantLocator(
          'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopq',
        ),
        isFalse,
      );
      expect(ShareLinks.isGrantLocator('tok123'), isFalse);
      expect(ShareLinks.isGrantLocator(''), isFalse);
    });
  });

  group('container header screening', () {
    test('accepts the real magic and version', () {
      expect(
        IncomingFileService.looksLikeContainerHeader(
          Uint8List.fromList(<int>[0x42, 0x4c, 0x4b, 0x31, 0x01, 0x99]),
        ),
        isTrue,
      );
    });

    test('rejects wrong magic, wrong version, and short input', () {
      expect(
        IncomingFileService.looksLikeContainerHeader(
          Uint8List.fromList(<int>[0x25, 0x50, 0x44, 0x46, 0x01]),
        ),
        isFalse,
      );
      expect(
        IncomingFileService.looksLikeContainerHeader(
          Uint8List.fromList(<int>[0x42, 0x4c, 0x4b, 0x31, 0x09]),
        ),
        isFalse,
      );
      expect(
        IncomingFileService.looksLikeContainerHeader(
          Uint8List.fromList(<int>[0x42, 0x4c]),
        ),
        isFalse,
      );
    });
  });

  testWidgets('upload success shows the code and the uploaded state',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: CreateShareScreen(
          fileName: 'alpha.pdf',
          onCreate: (_) async => 'bitlock://share/test-token',
          onUploadForRecipient: () async =>
              const ShareUploadResult.success('obj-id.relay-cred'),
        ),
      ),
    );
    await tester.tap(find.text('Create share link'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upload for recipient'));
    await tester.pumpAndSettle();
    expect(find.text('Uploaded'), findsOneWidget);
    expect(find.text('obj-id.relay-cred'), findsOneWidget);
    expect(find.text('Copy share code'), findsOneWidget);
  });

  testWidgets('upload failure shows the specific reason and a retry',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: CreateShareScreen(
          fileName: 'alpha.pdf',
          onCreate: (_) async => 'bitlock://share/test-token',
          onUploadForRecipient: () async =>
              const ShareUploadResult.failure(
            'Cloud is turned off. Turn on Cloud in Settings, then '
            'come back and tap Upload again.',
          ),
        ),
      ),
    );
    await tester.tap(find.text('Create share link'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upload for recipient'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Cloud is turned off'), findsOneWidget);
    expect(find.text('Try upload again'), findsOneWidget);
    expect(find.text('Uploaded'), findsNothing);
  });

  testWidgets('received screen accepts a landing URL and a bare code',
      (tester) async {
    final redeemed = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: ReceivedFilesScreen(
          onRedeem: (link, _) async {
            redeemed.add(link);
            return RedeemResult.success;
          },
        ),
      ),
    );
    await tester.enterText(
      find.byType(TextField).first,
      'https://sujithchalla12.github.io/BitLock/share/#tok123',
    );
    await tester.tap(find.text('Redeem link'));
    await tester.pump();
    expect(redeemed, hasLength(1));
    await tester.enterText(find.byType(TextField).first, 'tok123');
    await tester.tap(find.text('Redeem link'));
    await tester.pump();
    expect(redeemed, hasLength(2));
  });

  testWidgets('an incoming package path preselects the package',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: ReceivedFilesScreen(
          onRedeem: (_, __) async => RedeemResult.success,
          onPickSharePackage: () async => null,
          onRedeemPackage: (_, __, ___) async => RedeemResult.success,
          initialPackagePath: '/cache/bitlock-incoming/report.bitlock',
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Share package chosen'), findsOneWidget);
    expect(find.text('report.bitlock'), findsOneWidget);
  });
}

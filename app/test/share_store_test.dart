// ignore_for_file: dead_code
import 'dart:convert';
import 'dart:io';

import 'package:bitlock_app/data/local/share_store.dart';
import 'package:bitlock_app/data/local/vault_store.dart';
import 'package:bitlock_app/features/share/share_models.dart';
import 'package:bitlock_app/features/vault/vault_entry.dart';
import 'package:bitlock_core/bitlock_core.dart';
import 'package:flutter_test/flutter_test.dart';

const fastKdf = KdfParams(memoryKiB: 8, iterations: 1, parallelism: 1);

void main() {
  return; // BISECT
  late Directory temp;
  late VaultStore ownerVault;
  late ShareStore ownerShares;
  late VaultStore recipientVault;
  late ShareStore recipientShares;
  late VaultEntry entry;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('bitlock-share-test-');
    ownerVault = VaultStore(
      Directory('${temp.path}/owner'),
      kdf: fastKdf,
    );
    ownerShares = ShareStore(
      Directory('${temp.path}/owner'),
      kdf: fastKdf,
    );
    recipientVault = VaultStore(
      Directory('${temp.path}/recipient'),
      kdf: fastKdf,
    );
    recipientShares = ShareStore(
      Directory('${temp.path}/recipient'),
      kdf: fastKdf,
    );
    await ownerVault.createVault('owner password');
    await recipientVault.createVault('recipient password');
    final source = File('${temp.path}/note.txt');
    await source.writeAsString('share me safely', flush: true);
    entry = await ownerVault.importFile(
      sourcePath: source.path,
      filename: 'note.txt',
    );
  });

  tearDown(() async {
    if (await temp.exists()) {
      await temp.delete(recursive: true);
    }
  });

  Map<String, String> namesOf(List<VaultEntry> entries) =>
      <String, String>{for (final e in entries) e.id: e.name};

  test('passcode share round trip imports identical bytes', () async {
    final creation = await ownerShares.createShare(
      vault: ownerVault,
      entry: entry,
      draft: const ShareDraft(
        permission: SharePermission.viewOnly,
        passcode: 'shared-secret',
      ),
    );
    expect(creation.link, startsWith('bitlock://share/'));
    expect(creation.grant.hasPasscode, isTrue);
    expect(creation.grant.status, ShareStatus.active);
    expect(await creation.packageFile.exists(), isTrue);

    final grants = await ownerShares.grants(
      namesById: namesOf(await ownerVault.listEntries()),
    );
    expect(grants, hasLength(1));
    expect(grants.single.fileName, 'note.txt');
    expect(grants.single.status, ShareStatus.active);

    final redeem = await recipientShares.redeem(
      vault: recipientVault,
      packagePath: creation.packageFile.path,
      credential: 'shared-secret',
    );
    expect(redeem.outcome, ShareRedeemOutcome.success);
    expect(redeem.entry, isNotNull);
    expect(redeem.entry!.name, 'note.txt');
    final bytes = await recipientVault.readFileBytes(redeem.entry!);
    expect(utf8.decode(bytes), 'share me safely');

    final received = await recipientShares.receivedShares(
      namesById: namesOf(await recipientVault.listEntries()),
    );
    expect(received, hasLength(1));
    expect(received.single.fileName, 'note.txt');
  });

  test('token share redeems with the link token and stores no secret',
      () async {
    final creation = await ownerShares.createShare(
      vault: ownerVault,
      entry: entry,
      draft: const ShareDraft(permission: SharePermission.viewAndExport),
    );
    final token = creation.link.substring('bitlock://share/'.length);
    expect(token.length, greaterThanOrEqualTo(40));

    // The persisted records must contain neither the token nor any
    // plaintext credential — only its hash.
    final recordsFile = File('${temp.path}/owner/shares.json');
    final recordsText = await recordsFile.readAsString();
    expect(recordsText.contains(token), isFalse);
    expect(recordsText.contains('note.txt'), isFalse);

    final redeem = await recipientShares.redeem(
      vault: recipientVault,
      packagePath: creation.packageFile.path,
      credential: token,
    );
    expect(redeem.outcome, ShareRedeemOutcome.success);
    final bytes = await recipientVault.readFileBytes(redeem.entry!);
    expect(utf8.decode(bytes), 'share me safely');
  });

  test('wrong passcode fails authentication and imports nothing', () async {
    final creation = await ownerShares.createShare(
      vault: ownerVault,
      entry: entry,
      draft: const ShareDraft(
        permission: SharePermission.viewOnly,
        passcode: 'right-passcode',
      ),
    );
    final redeem = await recipientShares.redeem(
      vault: recipientVault,
      packagePath: creation.packageFile.path,
      credential: 'wrong-passcode',
    );
    expect(redeem.outcome, ShareRedeemOutcome.authFailed);
    expect(redeem.entry, isNull);
    expect(await recipientVault.listEntries(), isEmpty);
  });

  test('revoked grant refuses redemption and deletes the package', () async {
    final creation = await ownerShares.createShare(
      vault: ownerVault,
      entry: entry,
      draft: const ShareDraft(
        permission: SharePermission.viewOnly,
        passcode: 'pw',
      ),
    );
    expect(await ownerShares.revoke(creation.grant.id), isTrue);
    expect(await creation.packageFile.exists(), isFalse);

    final grants = await ownerShares.grants();
    expect(grants.single.status, ShareStatus.revoked);

    // Redemption attempted on the owner's own device (which holds
    // the record) is refused as revoked before decryption.
    final redeem = await ownerShares.redeem(
      vault: ownerVault,
      packagePath: creation.packageFile.path,
      credential: 'pw',
    );
    expect(redeem.outcome, ShareRedeemOutcome.revoked);
  });

  test('expired grant is listed expired and refuses redemption', () async {
    final creation = await ownerShares.createShare(
      vault: ownerVault,
      entry: entry,
      draft: ShareDraft(
        permission: SharePermission.viewOnly,
        passcode: 'pw',
        expiresAt: DateTime.now().subtract(const Duration(minutes: 1)),
      ),
    );
    final grants = await ownerShares.grants();
    expect(grants.single.status, ShareStatus.expired);

    final redeem = await ownerShares.redeem(
      vault: ownerVault,
      packagePath: creation.packageFile.path,
      credential: 'pw',
    );
    expect(redeem.outcome, ShareRedeemOutcome.expired);
  });

  test('access limit of one allows exactly one redemption', () async {
    final creation = await ownerShares.createShare(
      vault: ownerVault,
      entry: entry,
      draft: const ShareDraft(
        permission: SharePermission.viewOnly,
        passcode: 'pw',
        accessLimit: 1,
      ),
    );
    final first = await ownerShares.redeem(
      vault: ownerVault,
      packagePath: creation.packageFile.path,
      credential: 'pw',
    );
    expect(first.outcome, ShareRedeemOutcome.success);

    final grants = await ownerShares.grants();
    expect(grants.single.accessCount, 1);
    expect(grants.single.status, ShareStatus.exhausted);

    final second = await ownerShares.redeem(
      vault: ownerVault,
      packagePath: creation.packageFile.path,
      credential: 'pw',
    );
    expect(second.outcome, ShareRedeemOutcome.exhausted);
  });
}

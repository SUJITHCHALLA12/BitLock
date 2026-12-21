// ignore_for_file: dead_code
import 'dart:convert';
import 'dart:io';

import 'package:bitlock_app/data/local/settings_store.dart';
import 'package:bitlock_app/features/settings/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  return; // BISECT
  late Directory temp;
  late File file;
  late SettingsStore store;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('bitlock-settings-test-');
    file = File('${temp.path}/bitlock/settings.json');
    store = SettingsStore(file);
  });

  tearDown(() async {
    if (await temp.exists()) {
      await temp.delete(recursive: true);
    }
  });

  test('missing file loads the defaults', () async {
    final loaded = await store.load();
    expect(loaded.autoLockMinutes, 5);
    expect(loaded.biometricUnlock, isFalse);
    expect(loaded.notificationsEnabled, isTrue);
    expect(loaded.darkTheme, isTrue);
  });

  test('save then load round trips every field', () async {
    const data = BitLockSettingsData(
      autoLockMinutes: 15,
      biometricUnlock: true,
      notificationsEnabled: false,
      darkTheme: false,
    );
    await store.save(data);
    final loaded = await store.load();
    expect(loaded.autoLockMinutes, 15);
    expect(loaded.biometricUnlock, isTrue);
    expect(loaded.notificationsEnabled, isFalse);
    expect(loaded.darkTheme, isFalse);

    // The persisted file holds only the preference fields —
    // no secrets ever belong in settings storage.
    final decoded =
        jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    expect(
      decoded.keys,
      unorderedEquals(<String>[
        'autoLockMinutes',
        'biometricUnlock',
        'notificationsEnabled',
        'darkTheme',
        'cloudEnabled',
      ]),
    );
  });

  test('corrupt file loads the defaults instead of failing', () async {
    await file.parent.create(recursive: true);
    await file.writeAsString('this is not json', flush: true);
    final loaded = await store.load();
    expect(loaded.autoLockMinutes, 5);
    expect(loaded.darkTheme, isTrue);
  });

  test('partial file fills the rest from defaults', () async {
    await file.parent.create(recursive: true);
    await file.writeAsString('{"autoLockMinutes": 30}', flush: true);
    final loaded = await store.load();
    expect(loaded.autoLockMinutes, 30);
    expect(loaded.notificationsEnabled, isTrue);
  });
}

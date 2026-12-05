import 'dart:convert';
import 'dart:io';

import '../../features/settings/settings_screen.dart';

/// Persists [BitLockSettingsData] as JSON on disk.
///
/// The settings values hold no secrets — no passwords, keys, or
/// tokens ever belong in settings storage (see the settings data
/// class) — so a plain JSON file in the app documents directory is
/// the right store. Writes go through a temp file renamed into
/// place, so an interrupted write cannot leave a torn file behind;
/// a missing or corrupt file loads as the defaults rather than
/// failing, because losing preferences must never lock the user out
/// of their vault.
class SettingsStore {
  /// Creates a store backed by [file].
  SettingsStore(this.file);

  /// The JSON file holding the settings.
  final File file;

  /// Loads the persisted settings, or the defaults when the file is
  /// missing, unreadable, or does not parse.
  Future<BitLockSettingsData> load() async {
    try {
      if (!await file.exists()) {
        return const BitLockSettingsData();
      }
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) {
        return const BitLockSettingsData();
      }
      const defaults = BitLockSettingsData();
      return BitLockSettingsData(
        autoLockMinutes:
            decoded['autoLockMinutes'] as int? ?? defaults.autoLockMinutes,
        biometricUnlock:
            decoded['biometricUnlock'] as bool? ?? defaults.biometricUnlock,
        notificationsEnabled: decoded['notificationsEnabled'] as bool? ??
            defaults.notificationsEnabled,
        darkTheme: decoded['darkTheme'] as bool? ?? defaults.darkTheme,
        cloudEnabled:
            decoded['cloudEnabled'] as bool? ?? defaults.cloudEnabled,
      );
    } on Object {
      return const BitLockSettingsData();
    }
  }

  /// Persists [data], replacing any previous settings.
  Future<void> save(BitLockSettingsData data) async {
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(
      jsonEncode(<String, Object>{
        'autoLockMinutes': data.autoLockMinutes,
        'biometricUnlock': data.biometricUnlock,
        'notificationsEnabled': data.notificationsEnabled,
        'darkTheme': data.darkTheme,
        'cloudEnabled': data.cloudEnabled,
      }),
      flush: true,
    );
    await temp.rename(file.path);
  }
}

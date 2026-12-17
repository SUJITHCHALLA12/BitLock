# Play Store readiness checklist (issue #10)

Status: **checklist prepared 2026-12-17; go/no-go is the owner's
decision.** BitLock is distributed via GitHub releases today. Nothing
here has been submitted to Play.

## Verified from the repo

- [x] **Signing**: one stable upload keystore signs every distributed
  build, restored in CI from repository secrets (decision #12). The
  same key can serve as the Play upload key.
- [x] **Versioning**: `versionName+versionCode` come from
  `app/pubspec.yaml` (0.2.4+6); About reads the real package version
  at runtime, so the store listing and the app cannot drift apart.
- [x] **Backup posture**: `android:allowBackup="false"` and
  `usesCleartextTraffic="false"` are set in the main manifest.
- [x] **Declared permissions (main manifest)**: none. The app asks for
  no runtime permissions in its own manifest; file access goes
  through the system picker (SAF), not broad storage access.

## Must check before submitting (owner / build-time)

- [ ] **targetSdk**: `app/android/app/build.gradle` defers to
  `flutter.targetSdkVersion` (CI pins Flutter 3.35.7 for APK
  builds). Read the value out of a built APK/AAB
  (`aapt2 dump badging`) and compare it with Play's current target
  API requirement at submission time — Play raises this yearly, so a
  number written here would go stale.
- [ ] **Merged-manifest permissions**: plugins can inject permissions
  during manifest merging. Dump the merged manifest of the release
  build and justify every permission for the data-safety form
  (expect at least `INTERNET` for the optional cloud layer; confirm
  nothing else rides along).
- [ ] **AAB, not APK**: Play requires an Android App Bundle. The
  current workflow builds and publishes an APK to GitHub releases; a
  Play build needs `flutter build appbundle` plus a decision on
  Play App Signing (recommended: enrol, keep the existing keystore
  as the upload key only).
- [ ] **Data-safety form**: declare the optional Supabase cloud layer
  honestly — ciphertext-only backup/share relay, anonymous account,
  no plaintext, password, or key leaves the device (decision #16).
  "No data collected" would be false while the cloud layer exists,
  even though it is off unless configured.
- [ ] **Privacy policy URL**: required for any listing; none exists
  yet. It must cover the cloud layer and the share landing page.
- [ ] **Store listing assets**: icon (exists in-repo), screenshots,
  short/full description, category, contact email. Screenshots must
  not show a real vault.
- [ ] **Name clearance**: decision #7 records "BitLock" as a working
  name pending trademark/Play/domain clearance. Clear it before a
  public listing, not after.
- [ ] **Account requirements**: Play developer account, and for new
  personal accounts the closed-testing requirement (a set number of
  testers for a set period) before production access — confirm the
  current rule when registering.

## Blockers summary

No code blocker found in the repo. The blockers are: name clearance
(#7), privacy policy, data-safety answers for the cloud layer, an
AAB/Play-signing build path, and the owner's go/no-go. Record the
decision on issue #10.

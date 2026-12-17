## Summary

<!-- What changed and why. Link the issue: Closes #N only if fully resolved. -->

## Validation

<!-- Commands run and their results, e.g. `dart test` in packages/bitlock_core: all passed. -->

- [ ] Core: `dart analyze` and `dart test` in `packages/bitlock_core` (if core touched)
- [ ] App: `flutter analyze` and `flutter test` in `app/` (if app touched)
- [ ] Secret scan: `bash scripts/check_secrets.sh` clean
- [ ] New/changed behavior has tests, including negative cases for crypto/format changes
- [ ] Screenshots attached for visible app changes

## Security / format impact

<!--
None, or describe it: key handling, container format (docs/FORMAT.md +
vectors updated?), trust boundaries, new dependency (docs/DEPENDENCIES.md
entry added?). Known-answer vectors must not change silently.
-->

## Notes for reviewer

<!-- Anything to look at first, open questions, follow-ups left for later. -->

---
name: verify-before-pr
description: "Pre-PR and pre-release verification gate for OpenStrap Edge (flutter analyze, serial SQLite test suite, sibling SHA pin check, UI2 token/l10n audits, git hygiene, and APK verification). Trigger before committing final branch work, cutting an Edge Dev APK, or opening a PR. Do NOT trigger for exploratory read-only codebase questions or mid-TDD red-phase test runs."
---
# Verify Before PR & APK Release

Run every gate below and confirm fresh exit-0 output before opening a PR or shipping an APK:

## 1. Git & Pin Hygiene
1. Ensure no secrets, `.jks` keystores, `.env`, or `pubspec_overrides.yaml` are tracked (`git status --short`).
2. Confirm `pubspec.lock` resolves `openstrap_protocol` and `openstrap_analytics` from `git` (never `path`):
   ```bash
   bash .github/scripts/check_sibling_pins.sh
   ```
3. On upstream PR branches (`feat/...`), confirm zero personal `.agents/` leakage:
   ```bash
   git diff upstream/main..HEAD -- .agents AGENTS.md
   ```

## 2. Static Analysis & Serial Test Suite
1. Run full Dart/Flutter analyzer:
   ```bash
   flutter analyze
   ```
2. Run targeted + regression tests serially (`--concurrency=1` prevents SQLite file races):
   ```bash
   flutter test --concurrency=1
   ```
3. Run UI2 token, contrast, and 10-language translation guards:
   ```bash
   flutter test --concurrency=1 test/ui2_tokens_test.dart test/ui2_contrast_test.dart test/ui_text_literals_translated_test.dart test/l10n_no_english_copies_test.dart
   ```

## 3. APK Packaging Check (When Touching Android / Native / Release)
1. Build release `arm64-v8a` APK (`OPENSTRAP_APP_ID_SUFFIX=.dev` for personal `Edge Dev` builds) and verify native libraries:
   ```bash
   python3 .github/scripts/verify_apk.py --variant arm64-v8a build/app/outputs/flutter-apk/app-release.apk
   ```
2. Confirm GitHub Actions CI passes green before merging any PR.

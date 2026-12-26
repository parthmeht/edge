---
trigger: model_decision
description: "Activate when building Android APKs, editing Gradle/CI workflows, updating sibling git pins, or cutting releases."
---
# Release, Sibling Pin & APK Build Guardrails

- **Sibling Pin Check:** Before committing `pubspec.yaml` or `pubspec.lock`, remove or temporarily move `pubspec_overrides.yaml`, run `flutter pub get`, and verify `bash .github/scripts/check_sibling_pins.sh` passes with `source: git` (never `source: path`).
- **Side-by-Side Personal APK (`Edge Dev`):**
  - Build personal fork APKs with `OPENSTRAP_APP_ID_SUFFIX=.dev` so the app installs as `wtf.openstrap.openstrap_edge.dev` (`"Edge Dev"`) alongside official OpenStrap Edge without signature or provider collisions.
  - Keep default unset builds (`OPENSTRAP_APP_ID_SUFFIX=""`) producing `wtf.openstrap.openstrap_edge` (`"Edge"`) for upstream compatibility.
- **APK Binary Verification:**
  - Build command: `OPENSTRAP_APP_ID_SUFFIX=.dev flutter build apk --release --target-platform android-arm64 --dart-define-from-file=.env`
  - Run `python3 .github/scripts/verify_apk.py --variant arm64-v8a build/app/outputs/flutter-apk/app-release.apk` (for `.dev` builds, invoke `verify_apk()` with `application_id="wtf.openstrap.openstrap_edge.dev"` as in `.github/workflows/personal-apk.yml`) and verify package badging via `aapt2 dump badging`.
- **Version Monotonicity:** Never drop or regress the `+BUILD` integer suffix on `version:` in `pubspec.yaml` (Android blocks installs on `versionCode` downgrades). Keep iOS extension `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` synced when bumping `version:`.
- **Branch Hygiene:** Keep `.agents/`, personal CI workflows, and fork-specific SHA pins on `personal/dev`; keep `feat/...` branches clean against `upstream/main` for public PRs to `OpenStrap/*`.

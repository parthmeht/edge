---
description: "Always-on invariants for parthmeht/edge (OpenStrap Edge Flutter fork)."
---
# OpenStrap Edge — Always-On Invariants

## Stack & Verification
- **Stack:** Flutter (`3.41.6` CI pin) / Dart 3, local SQLite (`sqflite`), sibling pure-Dart packages `openstrap_protocol` and `openstrap_analytics`.
- **Verify Command:** `flutter analyze && flutter test --concurrency=1` (`--concurrency=1` is mandatory; parallel workers race on real SQLite files).

## Workflow & Cost Guardrails
- **PR-First Workflow:** Never push directly to `main`. Work on feature branches (`feat/...` for upstream PRs, `personal/dev` for personal builds), run full verification, and wait for CI green before merging.
- **Zero-Cost / Local-First (`$0/mo`):** Keep the app 100% local-first and subscription-free. Never add paid cloud dependencies or commit secrets, keystores, `.env`, or `pubspec_overrides.yaml`.

## Hard Domain Invariants (P0)
1. **Commit Before ACK:** Persist decoded rows + sync cursor in one SQLite transaction *before* echoing `HISTORY_END` ACK (wearable trims flash on ACK).
2. **Never Fabricate Metrics:** Missing or uncalibrated input -> `null` / `Metric.absent` / `"—"`. Never impute defaults or cross-family units (`gen4` ADC vs `gen5` centi-°C).
3. **Immutable `kAlgoVersion` & Exact Sibling SHAs:** Bump `kAlgoVersion` (`lib/compute/derivation_engine.dart`) whenever derived output changes, and pin `openstrap_protocol` / `openstrap_analytics` to 40-char commit SHAs in `pubspec.yaml` + `pubspec.lock`.
4. **Local Day Labels, Absolute Timestamps:** Use `dayLabelOf()` (`lib/data/day_label.dart`) for calendar dates; keep epoch timestamps UTC/absolute; never assume 86400 s days (DST).
5. **UI Token & L10n Discipline:** Spend tokens exclusively from `lib/ui2/theme.dart` (`P.on`/`P.fill` WCAG AA, `F.n*` tabular numbers, `motion()` gate) and keep all 10 `.arb` locales / `localizedNotificationText` consistent.

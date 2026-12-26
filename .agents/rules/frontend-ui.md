---
trigger: glob
globs: "lib/ui2/**/*.dart, lib/theme/**/*.dart"
description: "UI2 token boundary, WCAG AA contrast, anti-slop No Flat KPI Cards, and 10-language l10n rules."
---
# UI2 & Frontend Design Rules

- **Strict Token Boundary (`lib/ui2/theme.dart`):** Never define ad-hoc colors, font sizes, radii, or animation durations outside `lib/ui2/theme.dart` (enforced by `test/ui2_tokens_test.dart`).
  - **Contrast:** Run raw `C.*` accents through `P.on(accent)` (text/icons) or `P.fill(accent)` + `P.inkOnFill` (surfaces) to guarantee WCAG AA 4.5:1 in light and dark themes (`test/ui2_contrast_test.dart`).
  - **Typography & Tabular Numerals:** Use bundled `Barlow Condensed` / `Manrope` styles (`F.*`), using `F.n*` tabular-numeral styles for live counters, BPM, weights, sets, and timers.
  - **Single Icon Pack:** Use `lucide_icons_flutter` exclusively (except the 3 bundled community SVGs in `assets/icons/`).
  - **Motion Gate:** Route animations through `motion(context, d)` / `animate(context, ...)` / `sheetMotion(context)` so Reduced Motion returns `Duration.zero`. Never use `.repeat(`.
- **No Flat KPI Cards:** Pair every headline metric with visual context (heart-rate trace, zone bar, ring/spiral gauge, pace bar, interval ladder, or baseline delta) — never generic AI-slop stat boxes.
- **Responsive Fit:** Verify mobile (`390px` width, text-scale safe, no horizontal overflow) and wide/tablet (`1280px`) layouts cleanly.
- **Honest Empty States & 10-Language L10n:** Explain absent measurements via `StatusCard` (never `"null"` or `"0"` for unmeasured data). Reuse `AppLocalizations` / `catalogueName` across all 10 `.arb` locales (`test/l10n_no_english_copies_test.dart`, `test/ui_text_literals_translated_test.dart`).

---
name: design-system
description: "Three-stage UI2 design workflow (Designer -> Animator -> Reviewer) using OpenStrap Edge's lib/ui2/theme.dart tokens, WCAG AA contrast solvers, and No Flat KPI Cards rule. Trigger when building or restyling Flutter screens/widgets under lib/ui2/. Do NOT trigger for pure BLE protocol, SQLite migration, background sync, or openstrap_analytics math tasks with no UI changes."
---
# OpenStrap Edge UI2 Design System Workflow

Activate this 3-stage workflow whenever creating or restyling screens or cards in `lib/ui2/`:

## Stage 1: Designer (Tokens & Honest Data Hierarchy)
1. **Token Exclusivity:** Import tokens only from `lib/ui2/theme.dart` (`C`, `P`, `F`, `S`, `R`). Never hardcode `Color(...)`, `TextStyle(...)`, `EdgeInsets.all(13)`, or `BorderRadius.circular(...)`.
2. **WCAG AA Contrast:** Resolve every accent via `p.on(C.purple)` for text/icons and `p.fill(C.purple)` + `p.inkOnFill` for filled pills/buttons across both light and dark themes.
3. **No Flat KPI Cards:** Pair every tabular numeral (`F.n*`) with visual structure — HR curve (`LineChart`), `PaceBar`, `IntervalLadder`, zone bar, or ring/gauge. Explain missing measurements honestly via `StatusCard` (never `"—"` or `"0"` without context).
4. **Localization:** Use `AppLocalizations.of(context)` / `catalogueName` across all 10 supported `.arb` locales.

## Stage 2: Animator (One Gated Moving Moment)
1. Add at most **one** purposeful transition or state animation per view.
2. Gate every duration through `motion(context, Motion.fast)` / `animate(context, ...)` / `sheetMotion(context)` so Reduced Motion resolves to `Duration.zero`.
3. Never call `.repeat(` anywhere in `lib/ui2/`.

## Stage 3: Reviewer (24-Point Unslop & Automated Token Audit)
1. Audit layout at `390px` mobile width (including `1.3x` text scaling) and `1280px` wide viewport for overflow, touch-target sizing (`>= 44dp`), and visual hierarchy.
2. Run automated token, contrast, font, and l10n gates:
   ```bash
   flutter test --concurrency=1 test/ui2_tokens_test.dart test/ui2_contrast_test.dart test/no_runtime_font_fetch_test.dart test/ui_text_literals_translated_test.dart test/l10n_no_english_copies_test.dart
   ```

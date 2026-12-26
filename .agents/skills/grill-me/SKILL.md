---
name: grill-me
description: "Structured Phase-1 design-tree interview (3-6 high-leverage multiple-choice questions with recommended defaults via ask_question) to align on requirements before touching code. Trigger before starting large, multi-repo, or ambiguous features across OpenStrap Edge/analytics/protocol. Do NOT trigger for trivial single-line bug fixes, explicit fully-specified tasks, or once a plan is already approved."
---
# Grill-Me Design Interview

Before writing code on an ambiguous or multi-component request:

1. **Recon First (Never Ask What the Code Answers):**
   - Inspect `lib/compute/`, `lib/data/`, `lib/ble/`, `lib/ui2/`, and sibling `openstrap_analytics` / `openstrap_protocol` packages so every question reflects real schemas, thresholds, and invariants.
   - Determine which of the 3 OpenStrap repos (`protocol`, `analytics`, `edge`) owns each part of the change.
2. **Map the Frontier Decision Tree (3–6 Questions per Round):**
   - Present all ready frontier decisions together via `ask_question`.
   - Prefix your recommended option first with `(Recommended)` and ground options in concrete physiological, UX, or architectural trade-offs (honesty/abstention policy, `kAlgoVersion` impact, 10-language l10n impact, personal fork vs upstream PR scope).
3. **Iterate Until Shared Understanding:**
   - Recompute downstream branches after each round until no design ambiguity remains, then write an actionable Implementation Plan before modifying production files.

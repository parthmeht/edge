---
trigger: glob
globs: "lib/ble/**/*.dart, lib/compute/**/*.dart, lib/data/**/*.dart, lib/health/**/*.dart, lib/notify/**/*.dart, lib/sync/**/*.dart"
description: "OpenStrap Edge 15 P0 BLE, SQLite, analytics isolate, and notification invariants."
---
# Backend, BLE, Storage & Compute Invariants

1. **Commit Before ACK (`lib/ble/ble_engine.dart`):** Commit decoded rows + sync cursor in one SQLite transaction before echoing the verbatim 8-byte `HISTORY_END` token. Never ACK a partial chunk.
2. **Time-Keyed `decoded_onehz` & `decoded_rr` (`lib/data/db.dart`):** `decoded_onehz` stays `INSERT OR REPLACE` on `(device_id, ts_ms)` (`''` reserved permanently for primary band); `NeutralSample` uses `INSERT OR IGNORE` + `UPDATE COALESCE` per field. Delete/replace matching `(device_id, ts_ms)` RR beats atomically.
3. **Never Impute or Fabricate (`lib/compute/`):** Absent input returns `null` / `Metric.absent`. Never convert `gen4` raw ADC skin temp as °C; only `gen5` carries centi-°C. Use `counterTicksPerWindow` for `gen5` `u16` `step_count` wrap/reset safety.
4. **Immutable `day_result` & `kAlgoVersion`:** Bump `kAlgoVersion` (`lib/compute/derivation_engine.dart`) with a changelog comment whenever derived output or pinned `openstrap_analytics` output changes.
5. **Exact Sibling SHA Pins:** Verify `pubspec.yaml` and `pubspec.lock` pin the exact 40-char commit SHA containing any cited `protocol`/`analytics` change.
6. **Local Calendar Labels:** Use `todayLabel()` / `dayLabelOf()` (`lib/data/day_label.dart`), never UTC `toIso8601String().substring(0, 10)` or `86400` s day math.
7. **Single Seam Per Concern:** One substrate decode (`substrate.dart`), one frame gate (`RecordGate`), one notification emitter (`NotificationCenter.emit`), one headless mutex (`HeadlessSyncGate.tryRun`).
8. **Pruning & Isolate Safety:** Never prune raw/decoded substrate for `partial` / unfinalized days. Run heavy staging/derivation inside `Isolate.run` (re-arming analytics globals inside the closure).
9. **SQLite & BLE Safety:** Keep `onUpgrade` migrations additive/idempotent and `_repairOpenSchema` self-healing; run `PRAGMA journal_mode=WAL` via `rawQuery` (never `execute` on Darwin). Keep live `0x28/0x2B/0x33` streams RAM-only and gate `dangerousCmds`. Reset boolean latches inside `try/finally`.

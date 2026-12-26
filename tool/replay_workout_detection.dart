// Read-only historical `.db` replay benchmark comparing workout auto-detection
// before (`kAlgoVersion 158`: sustained cardio only, no step cadence, no skin
// temperature, `defaultSportClassifier`) and after (`kAlgoVersion 159`:
// multi-modal detection with WHOOP 5/MG `step_count` cadence, calibrated
// `skin_temp_c`, and `physiologicalSportClassifier`).
//
// Usage:
//   dart run tool/replay_workout_detection.dart <backup.db> [--max-hr=N] [--rhr=N]
//
// Opens the backup strictly read-only via `sqflite_common_ffi` and prints a
// Markdown diff report to stdout. Never mutates the input database.
//
// Note on purity: `lib/compute/derivation_engine.dart` imports Flutter/sqflite
// plugins, so this CLI mirrors its two pure helpers
// (`replayStepMinutesFromSubstrate`, `replaySkinTempCFromSubstrate`) verbatim
// and reuses `Substrate`, `counterTicksPerWindow`, `plausibleHrOrNull`, and
// `estimatedMaxHr` directly. `test/replay_workout_detection_test.dart` asserts
// exact parity with `derivation_engine.dart`.
//
// Note on baseline fidelity: `openstrap_analytics` commit `bc1e453` baked
// Modality 2 (pulsatile set/rest clusters) and the marginal-stress onset guard
// directly into `AutoWorkoutDetector.detect` even when `stepMinutes` and
// `skinTempC` are null. Calling the live detector with null inputs would
// therefore credit the baseline with strength sessions that `kAlgoVersion 158`
// actually missed. [detectBaselineV158] ports the exact `openstrap_analytics`
// `1c00461` (`kAlgoVersion 158`) detector so the before/after delta is honest.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:openstrap_analytics/onehz.dart' as ana;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/compute/hr_max.dart' show estimatedMaxHr;
import 'package:openstrap_edge/compute/substrate.dart'
    show Substrate, counterTicksPerWindow, plausibleHrOrNull;

/// Cumulative step-counter wraparound modulus per band family.
/// Mirrors `DerivationEngine._stepCounterModulus`.
const Map<String, int> _stepCounterModulus = {'gen5': 65536};

/// Pure-Dart mirror of `workoutStepMinutesFromSubstrate` in
/// `lib/compute/derivation_engine.dart`.
List<ana.MinuteStepPoint>? replayStepMinutesFromSubstrate(Substrate s) {
  if (s.isEmpty) return null;
  final modulus = ana.calibrationFor(_stepCounterModulus, s.deviceFamily);
  if (modulus == null) return null;
  final firstMin = s.firstTs! ~/ 60;
  final lastMin = s.lastTs! ~/ 60;
  if (lastMin < firstMin) return null;
  final windows = <(int, int)>[
    for (var m = firstMin; m <= lastMin; m++) (m * 60, (m + 1) * 60),
  ];
  final ticks = counterTicksPerWindow(
    s,
    windows,
    cumulativeCounterModulus: modulus,
  );
  if (ticks == null) return null;
  final out = <ana.MinuteStepPoint>[];
  for (var i = 0; i < ticks.length; i++) {
    final t = ticks[i];
    if (t != null) {
      out.add(ana.MinuteStepPoint(firstMin + i, t));
    }
  }
  return out.isEmpty ? null : out;
}

/// Pure-Dart mirror of `workoutSkinTempCFromSubstrate` in
/// `lib/compute/derivation_engine.dart`.
List<ana.SkinTempPoint>? replaySkinTempCFromSubstrate(Substrate s) {
  if (s.deviceFamily != 'gen5' || s.isEmpty) return null;
  final out = <ana.SkinTempPoint>[];
  for (var i = 0; i < s.length && i < s.skinTemp.length; i++) {
    final raw = s.skinTemp[i];
    if (raw <= 0) continue;
    final tempC = raw / 100.0;
    if (tempC >= 20.0 && tempC <= 45.0) {
      out.add(ana.SkinTempPoint(s.tsSec[i], tempC));
    }
  }
  return out.isEmpty ? null : out;
}

/// Opens [dbPath] read-only, replays `kAlgoVersion 158` vs `kAlgoVersion 159`
/// workout auto-detection per local calendar day, and returns a Markdown report.
Future<String> replayWorkoutDetectionDb(
  String dbPath, {
  int? maxHrOverride,
  int? restingHrOverride,
}) async {
  if (maxHrOverride != null && maxHrOverride <= 0) {
    throw ArgumentError.value(maxHrOverride, 'maxHrOverride', 'must be > 0');
  }
  if (restingHrOverride != null && restingHrOverride <= 0) {
    throw ArgumentError.value(
        restingHrOverride, 'restingHrOverride', 'must be > 0');
  }
  if (!File(dbPath).existsSync()) {
    throw FileSystemException('Database file not found', dbPath);
  }

  sqfliteFfiInit();
  final db = await databaseFactoryFfi.openDatabase(
    dbPath,
    options: OpenDatabaseOptions(
      readOnly: true,
      singleInstance: false,
    ),
  );

  try {
    final tables = await _listTables(db);
    if (!tables.contains('decoded_onehz')) {
      return _renderEmptyReport(
        dbPath,
        'Database has no `decoded_onehz` table; nothing to replay.',
      );
    }

    final profile = await _loadProfileAnchors(db, tables);
    final explicitMaxHr = maxHrOverride ?? profile.maxHr;
    final ageYears = profile.ageYears;
    final hasAnyMaxHrAnchor = explicitMaxHr != null || ageYears != null;

    final maxRecTs = await _maxRecTs(db);
    final savedSpans = tables.contains('sessions')
        ? await _loadSavedSpans(db, fallbackEndSec: maxRecTs)
        : const <ana.SavedWorkoutSpan>[];

    final maxHrSource = maxHrOverride != null
        ? '--max-hr=$maxHrOverride override'
        : (profile.maxHr != null
            ? 'DB profile max_hr=${profile.maxHr}'
            : 'estimatedMaxHr(age=$ageYears, device_family)');

    final seenDates = <String>{};
    var daysScanned = 0;
    var daysScored = 0;
    var baselineTotal = 0;
    var newTotal = 0;
    var droppedTotal = 0;
    var newlyCaughtTotal = 0;
    var defragOrReclassTotal = 0;
    final tableRows = <String>[];

    await _forEachDecodedDay(db, (date, sub) async {
      seenDates.add(date);
      daysScanned++;
      if (!hasAnyMaxHrAnchor) return;

      final rhr = restingHrOverride ?? await _loadRestingHr(db, tables, date);
      if (rhr == null) {
        tableRows.add(
          '| $date | — | — | skipped (missing resting_hr) | — |',
        );
        return;
      }

      final dayMaxHr = explicitMaxHr ??
          estimatedMaxHr(ageYears, sub.deviceFamily)?.round();
      if (dayMaxHr == null) {
        tableRows.add(
          '| $date | — | — | skipped (no max_hr) | — |',
        );
        return;
      }

      daysScored++;
      final n = sub.length;
      final hrTs = <int>[];
      final hrBpm = <int>[];
      for (var i = 0; i < n; i++) {
        if (sub.hr[i] > 0 && sub.hrValidAt(i) != false) {
          hrTs.add(sub.tsSec[i]);
          hrBpm.add(sub.hr[i]);
        }
      }
      final mTs = <int>[];
      final mAx = <double>[];
      final mAy = <double>[];
      final mAz = <double>[];
      for (var i = 0; i < n; i++) {
        if (!sub.accelPresentAt(i)) continue;
        mTs.add(sub.tsSec[i]);
        mAx.add(sub.ax[i]);
        mAy.add(sub.ay[i]);
        mAz.add(sub.az[i]);
      }
      final motion = ana.AutoWorkoutDetector.motionPoints(mTs, mAx, mAy, mAz);

      final baseline = hrBpm.length < 60
          ? const <ana.DetectedWorkout>[]
          : detectBaselineV158(
              hrTs: hrTs,
              hrBpm: hrBpm,
              restingBpm: rhr,
              maxBpm: dayMaxHr,
              motion: motion,
              savedSpans: savedSpans,
              classify: ana.defaultSportClassifier,
            );

      final updated = hrBpm.length < 60
          ? const <ana.DetectedWorkout>[]
          : (ana.autoDetectWorkouts(
                hrTs: hrTs,
                hrBpm: hrBpm,
                restingBpm: rhr,
                maxBpm: dayMaxHr,
                motion: motion,
                stepMinutes: replayStepMinutesFromSubstrate(sub),
                skinTempC: replaySkinTempCFromSubstrate(sub),
                savedSpans: savedSpans,
                classify: ana.physiologicalSportClassifier,
              ).value ??
              const <ana.DetectedWorkout>[]);

      final diff = _diffDayBouts(baseline, updated);
      baselineTotal += baseline.length;
      newTotal += updated.length;
      droppedTotal += diff.dropped;
      newlyCaughtTotal += diff.newlyCaught;
      defragOrReclassTotal += diff.defragOrReclassified;

      final net = updated.length - baseline.length;
      final netStr = net > 0 ? '+$net' : '$net';
      final deltaNotes = <String>[
        if (diff.dropped > 0) 'dropped ${diff.dropped}',
        if (diff.newlyCaught > 0) 'new ${diff.newlyCaught}',
        if (diff.defragOrReclassified > 0)
          'defrag/reclass ${diff.defragOrReclassified}',
      ];
      final deltaCell =
          deltaNotes.isEmpty ? netStr : '$netStr (${deltaNotes.join(', ')})';
      final labelsCell = _formatLabels(baseline, updated);

      tableRows.add(
        '| $date | ${baseline.length} | ${updated.length} | '
        '$deltaCell | $labelsCell |',
      );
    });

    final archivedOnlyDays = tables.contains('substrate_archive')
        ? await _countArchivedOnlyDays(db, seenDates)
        : 0;

    if (!hasAnyMaxHrAnchor) {
      return _renderAbstainedReport(
        dbPath: dbPath,
        daysScanned: daysScanned,
        archivedOnlyDays: archivedOnlyDays,
      );
    }

    final buf = StringBuffer()
      ..writeln('# Workout Detection Replay Report')
      ..writeln()
      ..writeln('- **Database:** `$dbPath` (read-only)')
      ..writeln('- **Max HR source:** $maxHrSource')
      ..writeln(
          '- **Resting HR source:** ${restingHrOverride != null ? '--rhr=$restingHrOverride override' : 'day_result / metric_series'}')
      ..writeln(
          '- **Comparison:** Baseline (`kAlgoVersion 158`, sustained cardio, `defaultSportClassifier`) vs New (`kAlgoVersion 159`, multi-modal + step cadence + skin temp, `physiologicalSportClassifier`)')
      ..writeln()
      ..writeln('## Summary')
      ..writeln()
      ..writeln('- Days scanned: $daysScanned')
      ..writeln('- Days scored: $daysScored')
      ..writeln('- Baseline bouts: $baselineTotal')
      ..writeln('- New bouts: $newTotal')
      ..writeln('- **Dropped (likely false positives): $droppedTotal**')
      ..writeln(
          '- **Newly caught (strength/walk/HIIT): $newlyCaughtTotal**')
      ..writeln(
          '- **Defragmented / reclassified: $defragOrReclassTotal**');

    if (archivedOnlyDays > 0) {
      buf.writeln(
          '- Archived-only days (not in decoded_onehz): $archivedOnlyDays');
    }

    buf
      ..writeln()
      ..writeln('## Day-by-Day Diff')
      ..writeln()
      ..writeln('| Date | Baseline | New | Delta | Sport Labels |')
      ..writeln('| --- | ---: | ---: | --- | --- |');
    for (final row in tableRows) {
      buf.writeln(row);
    }
    return buf.toString();
  } finally {
    await db.close();
  }
}

class _ProfileAnchors {
  final int? ageYears;
  final int? maxHr;
  const _ProfileAnchors({this.ageYears, this.maxHr});
}

Future<Set<String>> _listTables(Database db) async {
  final rows = await db.rawQuery(
    "SELECT name FROM sqlite_master WHERE type = 'table'",
  );
  return {
    for (final r in rows)
      if (r['name'] is String) r['name'] as String,
  };
}

Future<_ProfileAnchors> _loadProfileAnchors(
  Database db,
  Set<String> tables,
) async {
  int? ageYears;
  int? maxHr;

  void applyProfileMap(Map<String, dynamic> m) {
    final a = _asNum(m['age'] ?? m['age_years']);
    if (a != null && a > 0) ageYears ??= a.round();
    final mx = _asNum(m['max_hr'] ?? m['maxHr']);
    if (mx != null && mx > 0) maxHr ??= mx.round();
  }

  // Primary real OpenStrap backup store: `backup_prefs.local_profile_json`.
  if (tables.contains('backup_prefs')) {
    final rows = await db.query(
      'backup_prefs',
      columns: ['key', 'value'],
      where: 'key = ?',
      whereArgs: ['local_profile_json'],
    );
    for (final r in rows) {
      final raw = r['value'];
      if (raw is String && raw.isNotEmpty) {
        final decoded = _tryDecodeJsonMap(raw);
        if (decoded != null) applyProfileMap(decoded);
      }
    }
  }

  // Defensive fallback for synthetic/older schemas with a `profile` table.
  if (tables.contains('profile') && (ageYears == null || maxHr == null)) {
    final rows = await db.rawQuery('SELECT * FROM profile LIMIT 1');
    if (rows.isNotEmpty) {
      applyProfileMap(rows.first);
    }
  }

  // Defensive fallback for `kv` key/value table.
  if (tables.contains('kv') && (ageYears == null || maxHr == null)) {
    final rows = await db.query(
      'kv',
      columns: ['key', 'value'],
      where: "key IN ('age', 'age_years', 'max_hr', 'local_profile_json')",
    );
    for (final r in rows) {
      final k = r['key'];
      final v = r['value'];
      if (k == 'local_profile_json' && v is String) {
        final decoded = _tryDecodeJsonMap(v);
        if (decoded != null) applyProfileMap(decoded);
      } else if (k == 'age' || k == 'age_years') {
        final a = _parseNum(v);
        if (a != null && a > 0) ageYears ??= a.round();
      } else if (k == 'max_hr') {
        final mx = _parseNum(v);
        if (mx != null && mx > 0) maxHr ??= mx.round();
      }
    }
  }

  return _ProfileAnchors(ageYears: ageYears, maxHr: maxHr);
}

Future<int?> _maxRecTs(Database db) async {
  final cols = await _columnsOf(db, 'decoded_onehz');
  final sourceClause = cols.contains('source') ? ' AND source IS NULL' : '';
  final rows = await db.rawQuery(
    'SELECT MAX(rec_ts) AS m FROM decoded_onehz '
    'WHERE rec_ts > 0$sourceClause',
  );
  if (rows.isEmpty) return null;
  return _asNum(rows.first['m'])?.toInt();
}

Future<List<ana.SavedWorkoutSpan>> _loadSavedSpans(
  Database db, {
  required int? fallbackEndSec,
}) async {
  final rows = await db.query(
    'sessions',
    columns: ['start_ts', 'end_ts', 'type'],
    where: 'start_ts IS NOT NULL',
  );
  final out = <ana.SavedWorkoutSpan>[];
  for (final r in rows) {
    final s = _asNum(r['start_ts'])?.toInt();
    final e = _asNum(r['end_ts'])?.toInt() ?? fallbackEndSec;
    if (s == null || e == null || e < s) continue;
    out.add(ana.SavedWorkoutSpan(s, e));
  }
  return out;
}

Future<int> _countArchivedOnlyDays(
  Database db,
  Set<String> decodedDates,
) async {
  final rows = await db.rawQuery(
    'SELECT DISTINCT utc_day FROM substrate_archive',
  );
  var extra = 0;
  for (final r in rows) {
    final dayIdx = _asNum(r['utc_day'])?.toInt();
    if (dayIdx == null) continue;
    final dt = DateTime.fromMillisecondsSinceEpoch(
      dayIdx * 86400 * 1000,
      isUtc: true,
    );
    if (!decodedDates.contains(_formatDate(dt))) extra++;
  }
  return extra;
}

Future<int?> _loadRestingHr(
  Database db,
  Set<String> tables,
  String date,
) async {
  if (tables.contains('day_result')) {
    final cols = await _columnsOf(db, 'day_result');
    final selectCols = <String>[
      if (cols.contains('rhr')) 'rhr',
      if (cols.contains('payload_json')) 'payload_json',
    ];
    if (selectCols.isNotEmpty) {
      final skippedClause = cols.contains('skipped') ? ' AND skipped = 0' : '';
      final rows = await db.query(
        'day_result',
        columns: selectCols,
        where: 'day_id = ?$skippedClause',
        whereArgs: [date],
        orderBy: cols.contains('algo_version') ? 'algo_version DESC' : null,
        limit: 1,
      );
      if (rows.isNotEmpty) {
        final r = rows.first;
        final colRhr = _asNum(r['rhr']);
        if (colRhr != null && colRhr > 0) return colRhr.round();
        final payloadRaw = r['payload_json'];
        if (payloadRaw is String && payloadRaw.isNotEmpty) {
          final payload = _tryDecodeJsonMap(payloadRaw);
          final scalars = payload?['scalars'];
          final fromScalars =
              scalars is Map ? _asNum(scalars['rhr'] ?? scalars['resting_hr']) : null;
          final fromRoot = _asNum(payload?['rhr'] ?? payload?['resting_hr']);
          final found = fromScalars ?? fromRoot;
          if (found != null && found > 0) return found.round();
        }
      }
    }
  }

  if (tables.contains('metric_series')) {
    final rows = await db.query(
      'metric_series',
      columns: ['value'],
      where: "date = ? AND key IN ('rhr', 'resting_hr')",
      whereArgs: [date],
      orderBy: "CASE key WHEN 'rhr' THEN 0 ELSE 1 END",
      limit: 1,
    );
    if (rows.isNotEmpty) {
      final v = _asNum(rows.first['value']);
      if (v != null && v > 0) return v.round();
    }
  }

  return null;
}

Future<Set<String>> _columnsOf(Database db, String table) async {
  final info = await db.rawQuery('PRAGMA table_info($table)');
  return {
    for (final r in info)
      if (r['name'] is String) r['name'] as String,
  };
}

class _DayAccumulator {
  final tsSec = <int>[];
  final hr = <int>[];
  final ax = <double>[];
  final ay = <double>[];
  final az = <double>[];
  final spo2Red = <int>[];
  final spo2Ir = <int>[];
  final skinTemp = <int>[];
  final skinContact = <int>[];
  final stepCount = <int>[];
  final hrValid = <int>[];
  final bandSleepState = <int>[];
  final families = <String>{};
  final deviceIds = <String>{};
  String? _skinTempUnit;

  /// Matches `derive_prepare.dart`'s `_skinTempFor` one-unit-per-day rule:
  /// - `gen4` uses `skin_temp_cand` (raw ADC; `skin_temp_raw` is NOT a temp).
  /// - `gen5` uses `skin_temp_c` (REAL °C), stored in centi-°C (`(c * 100).round()`).
  int _skinTempFor(int? tempRaw, double? tempC) {
    final unit = tempRaw != null ? 'raw' : (tempC != null ? 'c' : null);
    if (unit == null) return 0;
    _skinTempUnit ??= unit;
    if (unit != _skinTempUnit) return 0;
    return unit == 'raw' ? tempRaw! : (tempC! * 100).round();
  }

  void addRow(Map<String, Object?> row) {
    final recTs = _asNum(row['rec_ts'])?.toInt();
    if (recTs == null) return;
    if (tsSec.isNotEmpty && recTs <= tsSec.last) return;

    final fam = row['device_family'];
    if (fam is String && fam.isNotEmpty) families.add(fam);
    final devId = row['device_id'];
    if (devId is String && devId.isNotEmpty) deviceIds.add(devId);

    tsSec.add(recTs);
    hr.add(plausibleHrOrNull(_asNum(row['hr'])?.toInt() ?? 0) ?? 0);
    ax.add(_asNum(row['ax'])?.toDouble() ?? 0.0);
    ay.add(_asNum(row['ay'])?.toDouble() ?? 0.0);
    az.add(_asNum(row['az'])?.toDouble() ?? 0.0);
    spo2Red.add(0);
    spo2Ir.add(0);

    final tempCand = _asNum(row['skin_temp_cand'])?.toInt();
    final tempC = _asNum(row['skin_temp_c'])?.toDouble();
    skinTemp.add(_skinTempFor(tempCand, tempC));
    skinContact.add(0);
    stepCount.add(_asNum(row['step_count'])?.toInt() ?? -1);
    hrValid.add(_asNum(row['hr_valid'])?.toInt() ?? -1);
    bandSleepState.add(-1);
  }

  Substrate build() => Substrate(
        tsSec: tsSec,
        hr: hr,
        rrTsMs: const [],
        rrMs: const [],
        ax: ax,
        ay: ay,
        az: az,
        spo2Red: spo2Red,
        spo2Ir: spo2Ir,
        skinTemp: skinTemp,
        skinContact: skinContact,
        stepCount: stepCount,
        hrValid: hrValid,
        bandSleepState: bandSleepState,
        deviceFamily: families.length == 1 ? families.first : null,
        deviceIds: deviceIds,
      );
}

const int _kReplayPageSize = 50000;

/// Streams `decoded_onehz` in bounded keyset pages (`pageSize` rows per query)
/// ordered by `rec_ts ASC, rowid ASC`, invoking [onDay] as each local calendar
/// day completes so peak RAM holds only ~1 day of 1 Hz rows even on
/// multi-month backups.
///
/// Filters `rec_ts > 0` and (when the column exists) `source IS NULL` to match
/// production `derivableSourceSql()` (`lib/data/db.dart:10789`), preventing
/// stray `rec_ts = 0` (`1970-01-01`) rows and imported rows from collapsing
/// `deviceFamily` to `null`.
Future<void> _forEachDecodedDay(
  Database db,
  Future<void> Function(String date, Substrate sub) onDay, {
  int pageSize = _kReplayPageSize,
}) async {
  final cols = await _columnsOf(db, 'decoded_onehz');
  final selectCols = <String>[
    'rowid AS _rid',
    'rec_ts',
    if (cols.contains('device_id')) 'device_id',
    if (cols.contains('hr')) 'hr',
    if (cols.contains('ax')) 'ax',
    if (cols.contains('ay')) 'ay',
    if (cols.contains('az')) 'az',
    if (cols.contains('step_count')) 'step_count',
    if (cols.contains('skin_temp_c')) 'skin_temp_c',
    if (cols.contains('skin_temp_cand')) 'skin_temp_cand',
    if (cols.contains('hr_valid')) 'hr_valid',
    if (cols.contains('device_family')) 'device_family',
  ];
  final sourceClause = cols.contains('source') ? ' AND source IS NULL' : '';

  var lastRecTs = 0;
  var lastRowId = -1;
  String? currentDate;
  _DayAccumulator? currentAcc;

  while (true) {
    final rows = await db.rawQuery(
      'SELECT ${selectCols.join(', ')} FROM decoded_onehz '
      'WHERE rec_ts > 0$sourceClause '
      'AND (rec_ts > ? OR (rec_ts = ? AND rowid > ?)) '
      'ORDER BY rec_ts ASC, rowid ASC '
      'LIMIT ?',
      [lastRecTs, lastRecTs, lastRowId, pageSize],
    );
    if (rows.isEmpty) break;

    for (final r in rows) {
      final recTs = _asNum(r['rec_ts'])?.toInt();
      final rid = _asNum(r['_rid'])?.toInt();
      if (recTs == null || rid == null) continue;
      lastRecTs = recTs;
      lastRowId = rid;

      final date = _formatDate(
        DateTime.fromMillisecondsSinceEpoch(recTs * 1000),
      );
      if (currentDate != null && date != currentDate) {
        await onDay(currentDate, currentAcc!.build());
        currentAcc = null;
      }
      currentDate = date;
      (currentAcc ??= _DayAccumulator()).addRow(r);
    }

    if (rows.length < pageSize) break;
  }

  if (currentDate != null && currentAcc != null) {
    await onDay(currentDate, currentAcc.build());
  }
}

class _DayDiff {
  final int dropped;
  final int newlyCaught;
  final int defragOrReclassified;
  const _DayDiff({
    required this.dropped,
    required this.newlyCaught,
    required this.defragOrReclassified,
  });
}

_DayDiff _diffDayBouts(
  List<ana.DetectedWorkout> baseline,
  List<ana.DetectedWorkout> updated,
) {
  final matchedNew = <int>{};
  var dropped = 0;
  var defragOrReclass = 0;

  final baseToNew = <int, List<int>>{};
  final newToBase = <int, List<int>>{};
  for (var bi = 0; bi < baseline.length; bi++) {
    final b = baseline[bi];
    for (var ni = 0; ni < updated.length; ni++) {
      final u = updated[ni];
      if (b.startSec <= u.endSec && u.startSec <= b.endSec) {
        baseToNew.putIfAbsent(bi, () => []).add(ni);
        newToBase.putIfAbsent(ni, () => []).add(bi);
        matchedNew.add(ni);
      }
    }
  }

  for (var bi = 0; bi < baseline.length; bi++) {
    final nMatches = baseToNew[bi];
    if (nMatches == null || nMatches.isEmpty) {
      dropped++;
      continue;
    }
    if (nMatches.length > 1) {
      defragOrReclass++;
    } else {
      final ni = nMatches.single;
      final bCount = newToBase[ni]!.length;
      if (bCount == 1 && baseline[bi].sport != updated[ni].sport) {
        defragOrReclass++;
      }
    }
  }

  for (var ni = 0; ni < updated.length; ni++) {
    final bMatches = newToBase[ni];
    if (bMatches != null && bMatches.length > 1) {
      defragOrReclass++;
    }
  }

  final newlyCaught = updated.length - matchedNew.length;
  return _DayDiff(
    dropped: dropped,
    newlyCaught: newlyCaught,
    defragOrReclassified: defragOrReclass,
  );
}

String _formatLabels(
  List<ana.DetectedWorkout> baseline,
  List<ana.DetectedWorkout> updated,
) {
  if (baseline.isEmpty && updated.isEmpty) return '—';
  if (baseline.isEmpty) return updated.map((b) => b.sport).join(', ');
  if (updated.isEmpty) {
    return '${baseline.map((b) => b.sport).join(', ')} → —';
  }
  return '${baseline.map((b) => b.sport).join(', ')} → '
      '${updated.map((b) => b.sport).join(', ')}';
}

String _renderEmptyReport(String dbPath, String message) => (StringBuffer()
      ..writeln('# Workout Detection Replay Report')
      ..writeln()
      ..writeln('- **Database:** `$dbPath` (read-only)')
      ..writeln('- **Status:** $message')
      ..writeln('- Days scanned: 0')
      ..writeln('- Days scored: 0'))
    .toString();

String _renderAbstainedReport({
  required String dbPath,
  required int daysScanned,
  required int archivedOnlyDays,
}) {
  final buf = StringBuffer()
    ..writeln('# Workout Detection Replay Report')
    ..writeln()
    ..writeln('- **Database:** `$dbPath` (read-only)')
    ..writeln(
        '- **Status:** Abstained — missing `age` / `max_hr` in database (pass `--max-hr=<N>` to override). No fabricated default ceiling was used.')
    ..writeln('- Days scanned: $daysScanned')
    ..writeln('- Days scored: 0');
  if (archivedOnlyDays > 0) {
    buf.writeln(
        '- Archived-only days (not in decoded_onehz): $archivedOnlyDays');
  }
  return buf.toString();
}

String _formatDate(DateTime dt) =>
    '${dt.year.toString().padLeft(4, '0')}-'
    '${dt.month.toString().padLeft(2, '0')}-'
    '${dt.day.toString().padLeft(2, '0')}';

num? _asNum(Object? v) => v is num ? v : null;

num? _parseNum(Object? v) {
  if (v is num) return v;
  if (v is String) return num.tryParse(v);
  return null;
}

Map<String, dynamic>? _tryDecodeJsonMap(String raw) {
  try {
    final decoded = jsonDecode(raw);
    return decoded is Map<String, dynamic> ? decoded : null;
  } catch (_) {
    return null;
  }
}

// ── Exact kAlgoVersion 158 Baseline Port (openstrap_analytics@1c00461) ───────

class _V158Window {
  int start;
  int end;
  final rests = <List<int>>[];
  _V158Window(this.start, this.end);
  bool inRest(int t) => rests.any((r) => t > r[0] && t < r[1]);
}

/// Faithful port of `openstrap_analytics@1c00461` `AutoWorkoutDetector.detect`
/// (sustained cardio only, no pulsatile strength clusters, no brisk walks, no
/// hot-shower skin-temp guard, no marginal-stress onset guard).
List<ana.DetectedWorkout> detectBaselineV158({
  required List<int> hrTs,
  required List<int> hrBpm,
  int? restingBpm,
  int? maxBpm,
  List<ana.MotionPoint>? motion,
  List<ana.SavedWorkoutSpan> savedSpans = const [],
  ana.SportClassifier classify = ana.defaultSportClassifier,
}) {
  const elevatedMarginBPM = 40;
  const hrrFloorFraction = 0.45;
  const maxWorkoutMin = 120;
  const minSustainedMin = 12.0;
  const maxDipS = 90;
  const maxGapS = 90;
  const mergeGapS = 5 * 60;
  const restBridgeMaxS = 15 * 60;
  const restBridgeHrrFraction = 0.15;
  const motionConfirmMean = 0.15;
  const onsetLookbackS = 180;
  const onsetWindowS = 180;
  const onsetRiseBpm = 25.0;

  final n = hrTs.length;
  if (n == 0 || maxBpm == null || restingBpm == null) return const [];
  final order = List<int>.generate(n, (i) => i)
    ..sort((a, b) => hrTs[a].compareTo(hrTs[b]));
  final ts = [for (final i in order) hrTs[i]];
  final bpm = [for (final i in order) hrBpm[i]];

  final rhr = restingBpm;
  final hrrFloor = (rhr + hrrFloorFraction * (maxBpm - rhr)).round();
  final floor = math.max(rhr + elevatedMarginBPM, hrrFloor);

  final spans = <List<int>>[];
  int? spanStart;
  var spanEnd = 0;
  int? dipStart;

  void closeSpan() {
    if (spanStart != null &&
        (spanEnd - spanStart!).toDouble() >= minSustainedMin * 60.0) {
      spans.add([spanStart!, spanEnd]);
    }
    spanStart = null;
    dipStart = null;
  }

  for (var k = 0; k < n; k++) {
    if (k > 0 && spanStart != null && ts[k] - ts[k - 1] > maxGapS) closeSpan();
    if (bpm[k] >= floor) {
      spanStart ??= ts[k];
      spanEnd = ts[k];
      dipStart = null;
    } else if (spanStart != null) {
      dipStart ??= ts[k];
      if (ts[k] - dipStart! > maxDipS) closeSpan();
    }
  }
  closeSpan();
  if (spans.isEmpty) return const [];

  final bridgeFloor = math.min(
    floor,
    (rhr + restBridgeHrrFraction * (maxBpm - rhr)).round(),
  );

  final joined = <List<int>>[];
  var curStart = spans[0][0];
  var curEnd = spans[0][1];
  for (var k = 1; k < spans.length; k++) {
    final next = spans[k];
    if (next[0] - curEnd < mergeGapS) {
      curEnd = math.max(curEnd, next[1]);
    } else {
      joined.add([curStart, curEnd]);
      curStart = next[0];
      curEnd = next[1];
    }
  }
  joined.add([curStart, curEnd]);

  final merged = <_V158Window>[];
  var cur = _V158Window(joined[0][0], joined[0][1]);
  for (var k = 1; k < joined.length; k++) {
    final next = joined[k];
    final gap = next[0] - cur.end;
    if (gap <= restBridgeMaxS &&
        next[1] - cur.start <= maxWorkoutMin * 60 &&
        !savedSpans.any(
          (s) => _overlaps(cur.start, next[1], s.startSec, s.endSec),
        ) &&
        _v158RestBridgeHolds(ts, bpm, cur.end, next[0], bridgeFloor, maxGapS)) {
      cur.rests.add([cur.end, next[0]]);
      cur.end = math.max(cur.end, next[1]);
    } else {
      merged.add(cur);
      cur = _V158Window(next[0], next[1]);
    }
  }
  merged.add(cur);

  final motionSeries = (motion == null || motion.isEmpty) ? null : motion;
  final results = <ana.DetectedWorkout>[];
  for (final span in merged) {
    final start = span.start;
    final end = span.end;
    final overCap = (end - start) > maxWorkoutMin * 60;
    if (savedSpans.any((s) => _overlaps(start, end, s.startSec, s.endSec))) {
      continue;
    }

    final winBpm = <int>[];
    var effortSum = 0;
    var effortCnt = 0;
    for (var k = 0; k < n; k++) {
      if (ts[k] >= start && ts[k] <= end) {
        winBpm.add(bpm[k]);
        if (!span.inRest(ts[k])) {
          effortSum += bpm[k];
          effortCnt++;
        }
      }
    }
    if (winBpm.isEmpty || effortCnt == 0) continue;
    if (effortSum / effortCnt < floor) continue;

    double? meanMotion;
    var motionCnt = 0;
    if (motionSeries != null) {
      var sum = 0.0;
      var cnt = 0;
      for (final p in motionSeries) {
        if (p.ts >= start && p.ts <= end && !span.inRest(p.ts)) {
          sum += p.intensity;
          cnt++;
        }
      }
      meanMotion = cnt == 0 ? null : sum / cnt;
      motionCnt = cnt;
      if (meanMotion != null && meanMotion < motionConfirmMean) {
        final preMean =
            _meanBpmInRange(ts, bpm, start - onsetLookbackS, start);
        final earlyMean = _meanBpmInRange(
          ts,
          bpm,
          start,
          math.min(end + 1, start + onsetWindowS),
        );
        if (preMean == null ||
            earlyMean == null ||
            (earlyMean - preMean) < onsetRiseBpm) {
          continue;
        }
      }
    }

    final motionKeeps = meanMotion != null &&
        meanMotion.isFinite &&
        meanMotion >= motionConfirmMean &&
        motionCnt * 2 >= effortCnt;
    if (overCap && !motionKeeps) continue;

    var sum = 0;
    var peak = winBpm.first;
    for (final v in winBpm) {
      sum += v;
      if (v > peak) peak = v;
    }
    final avg = (sum / winBpm.length).round();
    final durMin = (end - start) ~/ 60;
    final bout = ana.WorkoutBout(
      startSec: start,
      endSec: end,
      avgBpm: avg.toDouble(),
      peakBpm: peak.toDouble(),
      durationS: (end - start).toDouble(),
    );
    final feats = meanMotion == null
        ? null
        : ana.MotionFeatures(meanIntensity: meanMotion);
    results.add(ana.DetectedWorkout(
      startSec: start,
      endSec: end,
      avgBpm: avg,
      peakBpm: peak,
      durationMin: durMin,
      sport: classify(bout, feats),
    ));
  }
  return results;
}

bool _v158RestBridgeHolds(
  List<int> ts,
  List<int> bpm,
  int gapStart,
  int gapEnd,
  int bridgeFloor,
  int maxGapS,
) {
  var k = _lowerBoundInt(ts, gapStart);
  var prev = gapStart;
  var sum = 0;
  var cnt = 0;
  for (; k < ts.length && ts[k] <= gapEnd; k++) {
    if (ts[k] - prev > maxGapS) return false;
    prev = ts[k];
    if (ts[k] > gapStart && ts[k] < gapEnd) {
      sum += bpm[k];
      cnt++;
    }
  }
  if (gapEnd - prev > maxGapS) return false;
  return cnt > 0 && sum / cnt >= bridgeFloor;
}

int _lowerBoundInt(List<int> a, int target) {
  var lo = 0;
  var hi = a.length;
  while (lo < hi) {
    final mid = (lo + hi) >> 1;
    if (a[mid] < target) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return lo;
}

bool _overlaps(int aStart, int aEnd, int bStart, int bEnd) =>
    aStart <= bEnd && bStart <= aEnd;

double? _meanBpmInRange(List<int> ts, List<int> bpm, int lo, int hi) {
  var sum = 0;
  var cnt = 0;
  for (var k = 0; k < ts.length; k++) {
    if (ts[k] >= lo && ts[k] < hi) {
      sum += bpm[k];
      cnt++;
    }
  }
  return cnt == 0 ? null : sum / cnt;
}

Future<void> main(List<String> args) async {
  String? dbPath;
  int? maxHrOverride;
  int? rhrOverride;

  for (final arg in args) {
    if (arg == '--help' || arg == '-h') {
      stdout.writeln(
        'Usage: dart run tool/replay_workout_detection.dart <backup.db> '
        '[--max-hr=<N>] [--rhr=<N>]',
      );
      return;
    } else if (arg.startsWith('--max-hr=')) {
      final parsed = int.tryParse(arg.substring('--max-hr='.length));
      if (parsed == null || parsed <= 0) {
        stderr.writeln('Invalid --max-hr value: $arg');
        exitCode = 64;
        return;
      }
      maxHrOverride = parsed;
    } else if (arg.startsWith('--rhr=')) {
      final parsed = int.tryParse(arg.substring('--rhr='.length));
      if (parsed == null || parsed <= 0) {
        stderr.writeln('Invalid --rhr value: $arg');
        exitCode = 64;
        return;
      }
      rhrOverride = parsed;
    } else if (arg.startsWith('--')) {
      stderr.writeln('Unknown option: $arg');
      exitCode = 64;
      return;
    } else if (dbPath == null) {
      dbPath = arg;
    } else {
      stderr.writeln('Unexpected extra argument: $arg');
      exitCode = 64;
      return;
    }
  }

  if (dbPath == null) {
    stderr.writeln(
      'Usage: dart run tool/replay_workout_detection.dart <backup.db> '
      '[--max-hr=<N>] [--rhr=<N>]',
    );
    exitCode = 64;
    return;
  }

  final report = await replayWorkoutDetectionDb(
    dbPath,
    maxHrOverride: maxHrOverride,
    restingHrOverride: rhrOverride,
  );
  stdout.write(report);
}

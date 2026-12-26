import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/substrate.dart';

import '../tool/replay_workout_detection.dart';

/// Builds a synthetic temp SQLite DB matching OpenStrap's real backup schema.
Future<void> _createOpenStrapTables(Database db) async {
  await db.execute('''
    CREATE TABLE decoded_onehz (
      device_id TEXT NOT NULL DEFAULT '',
      ts_ms INTEGER NOT NULL DEFAULT 0,
      rec_ts INTEGER,
      counter INTEGER NOT NULL,
      hr INTEGER,
      ax REAL,
      ay REAL,
      az REAL,
      spo2_red_raw INTEGER,
      spo2_ir_raw INTEGER,
      skin_temp_raw INTEGER,
      step_count INTEGER,
      step_cadence INTEGER,
      activity_class INTEGER,
      skin_temp_c REAL,
      on_wrist INTEGER,
      hr_valid INTEGER,
      hr_alt INTEGER,
      ambient_raw INTEGER,
      skin_temp_cand INTEGER,
      device_family TEXT,
      source TEXT,
      PRIMARY KEY (device_id, ts_ms)
    )
  ''');
  await db.execute('''
    CREATE TABLE day_result (
      day_id TEXT NOT NULL,
      algo_version INTEGER NOT NULL,
      payload_json TEXT NOT NULL,
      window_json TEXT NOT NULL DEFAULT '{}',
      computed_at INTEGER NOT NULL,
      finalized INTEGER NOT NULL DEFAULT 0,
      rhr REAL,
      rmssd REAL,
      readiness REAL,
      skipped INTEGER NOT NULL DEFAULT 0,
      partial INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY (day_id, algo_version)
    )
  ''');
  await db.execute('''
    CREATE TABLE metric_series (
      date TEXT NOT NULL,
      key TEXT NOT NULL,
      value REAL,
      PRIMARY KEY (date, key)
    )
  ''');
  await db.execute('''
    CREATE TABLE sessions (
      id TEXT PRIMARY KEY,
      start_ts INTEGER NOT NULL,
      end_ts INTEGER,
      type TEXT NOT NULL,
      status TEXT NOT NULL,
      created_at INTEGER NOT NULL
    )
  ''');
  await db.execute('''
    CREATE TABLE backup_prefs (
      key TEXT PRIMARY KEY,
      type TEXT NOT NULL,
      value TEXT NOT NULL
    )
  ''');
  await db.execute('''
    CREATE TABLE substrate_archive (
      device_id TEXT NOT NULL DEFAULT '',
      utc_day INTEGER NOT NULL,
      codec INTEGER NOT NULL,
      from_ts INTEGER NOT NULL,
      to_ts INTEGER NOT NULL,
      onehz_rows INTEGER NOT NULL,
      rr_rows INTEGER NOT NULL,
      raw_bytes INTEGER NOT NULL,
      fingerprint INTEGER NOT NULL,
      tz_offset_min INTEGER,
      blob BLOB NOT NULL,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL,
      PRIMARY KEY (device_id, utc_day)
    )
  ''');
}

String _dateStr(DateTime dt) =>
    '${dt.year.toString().padLeft(4, '0')}-'
    '${dt.month.toString().padLeft(2, '0')}-'
    '${dt.day.toString().padLeft(2, '0')}';

/// Inserts 1 Hz decoded_onehz rows with exact unit-magnitude gravity vectors.
Future<void> _insertDayRows(
  Batch batch, {
  required int startTs,
  required int lengthSec,
  required int Function(int i) hrAt,
  required double Function(int i) motionStepRadAt,
  required int Function(int i) stepsPerMinuteAt,
  double? Function(int i)? skinTempCAt,
  int? Function(int i)? skinTempCandAt,
  int? Function(int i)? skinTempRawAt,
  int? Function(int i)? hrValidAt,
  String deviceFamily = 'gen5',
  String deviceId = 'whoop5-test',
  int startStepCounter = 100,
}) async {
  var theta = 0.0;
  var cumSteps = startStepCounter;
  var lastMinute = -1;
  var minuteBase = startStepCounter;
  for (var i = 0; i < lengthSec; i++) {
    final ts = startTs + i;
    final m = i ~/ 60;
    final secInMin = i % 60;
    if (m != lastMinute) {
      if (lastMinute >= 0) {
        minuteBase += stepsPerMinuteAt(lastMinute);
      }
      lastMinute = m;
    }
    final targetSpm = stepsPerMinuteAt(m);
    cumSteps = targetSpm < 0
        ? -1
        : (minuteBase + (targetSpm * secInMin) ~/ 60) % 65536;

    theta += motionStepRadAt(i);
    final ax = math.sin(theta);
    final ay = 0.0;
    final az = math.cos(theta);

    batch.insert('decoded_onehz', {
      'device_id': deviceId,
      'ts_ms': ts * 1000,
      'rec_ts': ts,
      'counter': i,
      'hr': hrAt(i),
      'ax': ax,
      'ay': ay,
      'az': az,
      'skin_temp_raw': skinTempRawAt?.call(i),
      'skin_temp_cand': skinTempCandAt?.call(i),
      'step_count': targetSpm < 0 ? null : cumSteps,
      'skin_temp_c': skinTempCAt?.call(i),
      'hr_valid': hrValidAt?.call(i) ?? 1,
      'device_family': deviceFamily,
    });
  }
}

void main() {
  late Directory tempDir;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('replay_workout_test_');
  });

  tearDown(() async {
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  Future<String> buildThreeDayGen5Db({
    bool includeProfile = true,
    bool includeArchiveExtraDay = false,
    bool includeMissingRhrDay = false,
    bool saveBriskWalkSession = false,
  }) async {
    final dbPath = p.join(tempDir.path, 'openstrap_backup.db');
    final db = await databaseFactoryFfi.openDatabase(dbPath);
    await _createOpenStrapTables(db);

    if (includeProfile) {
      await db.insert('backup_prefs', {
        'key': 'local_profile_json',
        'type': 'string',
        'value': jsonEncode({'age': 30, 'sex': 'm'}),
      });
    }

    // Use local midnight + 08:00 so calendar day grouping is deterministic.
    final d1 = DateTime(2026, 12, 20, 8, 0);
    final d2 = DateTime(2026, 12, 21, 8, 0);
    final d3 = DateTime(2026, 12, 22, 8, 0);
    final t1 = (d1.millisecondsSinceEpoch ~/ 1000 ~/ 60) * 60;
    final t2 = (d2.millisecondsSinceEpoch ~/ 1000 ~/ 60) * 60;
    final t3 = (d3.millisecondsSinceEpoch ~/ 1000 ~/ 60) * 60;

    final batch = db.batch();

    // Day 1: Hot shower false positive (18 min sharp HR onset, low motion,
    // 0 steps, rapid skin_temp_c jump 33.1 -> 36.4 °C).
    // Baseline (v158) detects 1 (`detected`); New (v159) drops it -> 0.
    await _insertDayRows(
      batch,
      startTs: t1,
      lengthSec: 4800,
      hrAt: (i) => (i >= 1800 && i < 2880) ? 132 : (i < 1800 ? 72 : 74),
      motionStepRadAt: (_) => 0.0,
      stepsPerMinuteAt: (_) => 0,
      skinTempCAt: (i) {
        if (i < 1800) return 33.1;
        if (i < 2040) return 33.1 + 3.3 * (i - 1800) / 240.0;
        if (i < 2880) return 36.4;
        return 34.0;
      },
    );
    batch.insert('day_result', {
      'day_id': _dateStr(d1),
      'algo_version': 158,
      'payload_json': jsonEncode({
        'scalars': {'rhr': 55.0},
      }),
      'computed_at': t1,
      'rhr': 55.0,
    });

    // Day 2: 8-set weight-training session (60s @ 132 bpm + rotating gravity
    // ~0.30 g/s, 180s rest @ 92 bpm + still gravity).
    // Baseline (v158) detects 0; New (v159) detects 1 (`weight_training`).
    // 8 sets × 60s + 7 rests × 180s = 1740s (29 min) starting at i = 1200.
    const setStart = 1200;
    const setLen = 60;
    const restLen = 180;
    const cycleLen = setLen + restLen;
    const totalStrengthSec = 8 * setLen + 7 * restLen; // 1740s
    await _insertDayRows(
      batch,
      startTs: t2,
      lengthSec: setStart + totalStrengthSec + 1260,
      hrAt: (i) {
        if (i < setStart || i >= setStart + totalStrengthSec) return 68;
        final off = i - setStart;
        final inCycle = off % cycleLen;
        return inCycle < setLen ? 132 : 92;
      },
      motionStepRadAt: (i) {
        if (i < setStart || i >= setStart + totalStrengthSec) return 0.0;
        final off = i - setStart;
        final inCycle = off % cycleLen;
        return inCycle < setLen ? 0.30 : 0.0;
      },
      stepsPerMinuteAt: (_) => 14,
      skinTempCAt: (_) => 33.2,
    );
    batch.insert('metric_series', {
      'date': _dateStr(d2),
      'key': 'rhr',
      'value': 55.0,
    });

    // Day 3: 28-min brisk walk (104 bpm < cardio floor, ~108 spm with a 1-min
    // crosswalk stop at minute 32).
    // Baseline (v158) detects 0; New (v159) detects 1 (`walking`).
    await _insertDayRows(
      batch,
      startTs: t3,
      lengthSec: 4200,
      hrAt: (i) => (i >= 1200 && i < 2880) ? 104 : 66,
      motionStepRadAt: (i) => (i >= 1200 && i < 2880) ? 0.22 : 0.0,
      stepsPerMinuteAt: (m) =>
          (m >= 20 && m < 48) ? (m == 32 ? 15 : 108) : 0,
      skinTempCAt: (_) => 33.0,
    );
    batch.insert('day_result', {
      'day_id': _dateStr(d3),
      'algo_version': 158,
      'payload_json': '{}',
      'computed_at': t3,
      'rhr': 55.0,
    });

    if (saveBriskWalkSession) {
      batch.insert('sessions', {
        'id': 'saved-walk-1',
        'start_ts': t3 + 1200,
        'end_ts': t3 + 2880,
        'type': 'walking',
        'status': 'saved',
        'created_at': t3 + 2880,
      });
    }

    if (includeMissingRhrDay) {
      final d4 = DateTime(2026, 12, 23, 8, 0);
      final t4 = (d4.millisecondsSinceEpoch ~/ 1000 ~/ 60) * 60;
      await _insertDayRows(
        batch,
        startTs: t4,
        lengthSec: 1800,
        hrAt: (_) => 68,
        motionStepRadAt: (_) => 0.0,
        stepsPerMinuteAt: (_) => 0,
      );
    }

    if (includeArchiveExtraDay) {
      final archivedDay =
          DateTime.utc(2026, 11, 1).millisecondsSinceEpoch ~/ 86400000;
      batch.insert('substrate_archive', {
        'device_id': 'whoop5-test',
        'utc_day': archivedDay,
        'codec': 1,
        'from_ts': archivedDay * 86400,
        'to_ts': archivedDay * 86400 + 3600,
        'onehz_rows': 3600,
        'rr_rows': 0,
        'raw_bytes': 100,
        'fingerprint': 1,
        'blob': Uint8List.fromList([1, 2, 3]),
        'created_at': archivedDay * 86400,
        'updated_at': archivedDay * 86400,
      });
    }

    await batch.commit(noResult: true);
    await db.close();
    return dbPath;
  }

  test('replays 3 synthetic gen5 days (shower dropped, strength & walk caught)',
      () async {
    final dbPath = await buildThreeDayGen5Db();
    final beforeBytes = await File(dbPath).readAsBytes();

    final report = await replayWorkoutDetectionDb(dbPath);

    // Read-only guarantee: backup file bytes must be completely unchanged.
    final afterBytes = await File(dbPath).readAsBytes();
    expect(afterBytes, equals(beforeBytes));

    // Summary metrics.
    expect(report, contains('Days scanned: 3'));
    expect(report, contains('Days scored: 3'));
    expect(report, contains('Baseline bouts: 1'));
    expect(report, contains('New bouts: 2'));
    expect(report, contains('Dropped (likely false positives): 1'));
    expect(report, contains('Newly caught (strength/walk/HIIT): 2'));
    expect(report, contains('Defragmented / reclassified: 0'));

    // Day-by-day diff table rows.
    expect(report, contains('| Date | Baseline | New | Delta | Sport Labels |'));
    expect(
      report,
      matches(RegExp(r'\| 2026-12-20 \| 1 \| 0 \| -1 .* \| .*detected.* \|')),
    );
    expect(
      report,
      matches(
        RegExp(r'\| 2026-12-21 \| 0 \| 1 \| \+1 .* \| .*weight_training.* \|'),
      ),
    );
    expect(
      report,
      matches(RegExp(r'\| 2026-12-22 \| 0 \| 1 \| \+1 .* \| .*walking.* \|')),
    );
  });

  test('abstains honestly when age/max_hr is missing and no override is passed',
      () async {
    final dbPath = await buildThreeDayGen5Db(includeProfile: false);
    final report = await replayWorkoutDetectionDb(dbPath);

    expect(report.toLowerCase(), contains('abstain'));
    expect(report, contains('--max-hr'));
    expect(report, contains('Days scored: 0'));
  });

  test('honors --max-hr and --rhr overrides when profile is absent', () async {
    final dbPath = await buildThreeDayGen5Db(includeProfile: false);
    final report = await replayWorkoutDetectionDb(
      dbPath,
      maxHrOverride: 187,
      restingHrOverride: 55,
    );

    expect(report, contains('Days scored: 3'));
    expect(report, contains('Dropped (likely false positives): 1'));
    expect(report, contains('Newly caught (strength/walk/HIIT): 2'));
  });

  test('skips days missing resting_hr and reports archived-only day count',
      () async {
    final dbPath = await buildThreeDayGen5Db(
      includeMissingRhrDay: true,
      includeArchiveExtraDay: true,
    );
    final report = await replayWorkoutDetectionDb(dbPath);

    expect(report, contains('Days scanned: 4'));
    expect(report, contains('Days scored: 3'));
    expect(report, contains('2026-12-23'));
    expect(report, contains('missing resting_hr'));
    expect(report, contains('Archived-only days (not in decoded_onehz): 1'));
  });

  test('excludes bouts overlapping saved sessions', () async {
    final dbPath = await buildThreeDayGen5Db(saveBriskWalkSession: true);
    final report = await replayWorkoutDetectionDb(dbPath);

    expect(
      report,
      contains('| 2026-12-22 | 0 | 0 | 0 | — |'),
    );
    expect(report, contains('Newly caught (strength/walk/HIIT): 1'));
  });

  test(
      'ignores stray rec_ts=0, non-null source rows, and skipped=1 day_result rows',
      () async {
    final dbPath = await buildThreeDayGen5Db();
    final db = await databaseFactoryFfi.openDatabase(dbPath);
    final d3 = DateTime(2026, 12, 22, 8, 0);
    final t3 = (d3.millisecondsSinceEpoch ~/ 1000 ~/ 60) * 60;

    // Stray rec_ts = 0 row (would otherwise produce a bogus 1970-01-01 day).
    await db.insert('decoded_onehz', {
      'device_id': 'stray-zero',
      'ts_ms': 0,
      'rec_ts': 0,
      'counter': 0,
      'hr': 72,
      'ax': 0.0,
      'ay': 0.0,
      'az': 1.0,
      'device_family': 'gen5',
    });

    // Imported row on the gen5 brisk-walk day with a different device_family.
    // Without `source IS NULL`, families.length becomes 2 -> deviceFamily = null,
    // silently disabling gen5 step cadence & skin temp for the entire day.
    await db.insert('decoded_onehz', {
      'device_id': 'hc-import',
      'ts_ms': (t3 + 600) * 1000,
      'rec_ts': t3 + 600,
      'counter': 0,
      'hr': 95,
      'ax': 0.0,
      'ay': 0.0,
      'az': 1.0,
      'device_family': 'gen4',
      'source': 'health_connect',
    });

    // Higher algo_version day_result marked skipped = 1 with a bogus RHR.
    await db.insert('day_result', {
      'day_id': _dateStr(d3),
      'algo_version': 159,
      'payload_json': '{}',
      'computed_at': t3 + 10,
      'rhr': 110.0,
      'skipped': 1,
    });
    await db.close();

    final report = await replayWorkoutDetectionDb(dbPath);

    expect(report, isNot(contains('1970-01-01')));
    expect(report, contains('Days scanned: 3'));
    expect(report, contains('Days scored: 3'));
    expect(
      report,
      matches(RegExp(r'\| 2026-12-22 \| 0 \| 1 \| \+1 .* \| .*walking.* \|')),
    );
  });

  test('replay step/skinTemp helpers match derivation_engine production parity',
      () {
    const baseMin = 29_000_000;
    const t0 = baseMin * 60;
    final ts = [for (var i = 0; i <= 120; i++) t0 + i];
    final steps = [
      for (var i = 0; i <= 120; i++)
        if (i < 30) 65535 else if (i < 60) 20 else 20 + (i - 60),
    ];
    final temps = [
      for (var i = 0; i <= 120; i++)
        if (i == 10) 500 else if (i == 20) 3345 else if (i == 30) 5000 else 3310,
    ];
    final gen5 = Substrate(
      tsSec: ts,
      hr: List<int>.filled(ts.length, 70),
      rrTsMs: const [],
      rrMs: const [],
      ax: List<double>.filled(ts.length, 0),
      ay: List<double>.filled(ts.length, 0),
      az: List<double>.filled(ts.length, 1),
      spo2Red: List<int>.filled(ts.length, 0),
      spo2Ir: List<int>.filled(ts.length, 0),
      skinTemp: temps,
      skinContact: List<int>.filled(ts.length, 1),
      stepCount: steps,
      deviceFamily: 'gen5',
    );

    final prodSteps = workoutStepMinutesFromSubstrate(gen5)!;
    final replaySteps = replayStepMinutesFromSubstrate(gen5)!;
    expect(
      replaySteps.map((e) => (e.minuteIndex, e.steps)).toList(),
      equals(prodSteps.map((e) => (e.minuteIndex, e.steps)).toList()),
    );

    final prodTemp = workoutSkinTempCFromSubstrate(gen5)!;
    final replayTemp = replaySkinTempCFromSubstrate(gen5)!;
    expect(
      replayTemp.map((e) => (e.ts, e.tempC)).toList(),
      equals(prodTemp.map((e) => (e.ts, e.tempC)).toList()),
    );

    final gen4 = Substrate(
      tsSec: ts,
      hr: List<int>.filled(ts.length, 70),
      rrTsMs: const [],
      rrMs: const [],
      ax: List<double>.filled(ts.length, 0),
      ay: List<double>.filled(ts.length, 0),
      az: List<double>.filled(ts.length, 1),
      spo2Red: List<int>.filled(ts.length, 0),
      spo2Ir: List<int>.filled(ts.length, 0),
      skinTemp: List<int>.filled(ts.length, 30000),
      skinContact: List<int>.filled(ts.length, 1),
      stepCount: List<int>.filled(ts.length, -1),
      deviceFamily: 'gen4',
    );
    expect(replayStepMinutesFromSubstrate(gen4), isNull);
    expect(replaySkinTempCFromSubstrate(gen4), isNull);
  });
}

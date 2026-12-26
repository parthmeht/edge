import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/substrate.dart';
import 'package:openstrap_edge/data/activity_store.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/models/activity_suggestion.dart';

Substrate _sub({
  required List<int> tsSec,
  required List<int> stepCount,
  List<int>? skinTemp,
  String? deviceFamily,
}) {
  final n = tsSec.length;
  return Substrate(
    tsSec: tsSec,
    hr: List<int>.filled(n, 65),
    rrTsMs: const [],
    rrMs: const [],
    ax: List<double>.filled(n, 0),
    ay: List<double>.filled(n, 0),
    az: List<double>.filled(n, 1),
    spo2Red: List<int>.filled(n, 0),
    spo2Ir: List<int>.filled(n, 0),
    skinTemp: skinTemp ?? List<int>.filled(n, 0),
    skinContact: List<int>.filled(n, 1),
    stepCount: stepCount,
    deviceFamily: deviceFamily,
  );
}

void main() {
  group('workoutStepMinutesFromSubstrate', () {
    // 60-second aligned UTC minute start.
    const baseMin = 29_000_000;
    const t0 = baseMin * 60;

    test('returns null on gen4 (stepCount: -1)', () {
      final s = _sub(
        tsSec: [for (var i = 0; i < 180; i++) t0 + i],
        stepCount: List<int>.filled(180, -1),
        deviceFamily: 'gen4',
      );
      expect(workoutStepMinutesFromSubstrate(s), isNull);
    });

    test('returns null on unknown deviceFamily even with counter values', () {
      final s = _sub(
        tsSec: [for (var i = 0; i < 180; i++) t0 + i],
        stepCount: [for (var i = 0; i < 180; i++) i],
        deviceFamily: null,
      );
      expect(workoutStepMinutesFromSubstrate(s), isNull);
    });

    test('credits u16 wraparound (65535 -> 20 = 21 ticks) on gen5', () {
      // 2 full minutes: [baseMin, baseMin + 1] closed by t0 + 120.
      final ts = [for (var i = 0; i <= 120; i++) t0 + i];
      final steps = [
        for (var i = 0; i <= 120; i++)
          if (i < 30) 65535 else if (i < 60) 20 else 20 + (i - 60),
      ];
      final s = _sub(tsSec: ts, stepCount: steps, deviceFamily: 'gen5');
      final mins = workoutStepMinutesFromSubstrate(s);
      expect(mins, isNotNull);
      final byMin = {for (final m in mins!) m.minuteIndex: m.steps};
      expect(byMin[baseMin], 21);
      expect(byMin[baseMin + 1], 60);
    });

    test('omits minute with 40000 -> 0 reboot reset on gen5', () {
      // 3 full minutes:
      //   min 0: 39990 -> 40000 (+10 ticks, clean)
      //   min 1: 40000 -> 0 (reboot reset, MUST be omitted)
      //   min 2: 0 -> 59 (+59 ticks, clean)
      final ts = [for (var i = 0; i <= 180; i++) t0 + i];
      final steps = [
        for (var i = 0; i <= 180; i++)
          if (i < 60)
            39990 + (i < 10 ? i : 10)
          else if (i < 90)
            40000
          else if (i < 120)
            0
          else
            i - 120,
      ];
      final s = _sub(tsSec: ts, stepCount: steps, deviceFamily: 'gen5');
      final mins = workoutStepMinutesFromSubstrate(s);
      expect(mins, isNotNull);
      final byMin = {for (final m in mins!) m.minuteIndex: m.steps};
      expect(byMin[baseMin], 10);
      expect(byMin.containsKey(baseMin + 1), isFalse);
      expect(byMin[baseMin + 2], 60);
    });
  });

  group('workoutSkinTempCFromSubstrate', () {
    const t0 = 1_766_200_000;

    test('returns null on gen4 (never converts raw ADC counts to °C)', () {
      final s = _sub(
        tsSec: [t0, t0 + 1, t0 + 2],
        stepCount: const [-1, -1, -1],
        skinTemp: const [30000, 30050, 30100],
        deviceFamily: 'gen4',
      );
      expect(workoutSkinTempCFromSubstrate(s), isNull);
    });

    test('converts centi-°C 3345 -> 33.45 and drops implausible 500 on gen5', () {
      final s = _sub(
        tsSec: [t0, t0 + 1, t0 + 2, t0 + 3, t0 + 4],
        stepCount: const [0, 0, 0, 0, 0],
        skinTemp: const [0, 500, 3345, 5000, 3410],
        deviceFamily: 'gen5',
      );
      final temps = workoutSkinTempCFromSubstrate(s);
      expect(temps, isNotNull);
      expect(temps!.length, 2);
      expect(temps[0].ts, t0 + 2);
      expect(temps[0].tempC, closeTo(33.45, 1e-9));
      expect(temps[1].ts, t0 + 4);
      expect(temps[1].tempC, closeTo(34.10, 1e-9));
    });

    test('returns null when all gen5 readings are zero or implausible', () {
      final s = _sub(
        tsSec: [t0, t0 + 1],
        stepCount: const [0, 0],
        skinTemp: const [0, 500],
        deviceFamily: 'gen5',
      );
      expect(workoutSkinTempCFromSubstrate(s), isNull);
    });
  });

  group('ActivityStore.reconcile stale workout cleanup & sport refresh', () {
    late Database db;
    late ActivityStore store;
    final day20 = DateTime(2026, 12, 20, 8, 0).millisecondsSinceEpoch ~/ 1000;
    final day19 = DateTime(2026, 12, 19, 8, 0).millisecondsSinceEpoch ~/ 1000;

    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });

    setUp(() async {
      await LocalDb.close();
      LocalDb.dbName = 'gen5_workout_detection_wiring_test.db';
      await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
      );
      db = await LocalDb.instance;
      await db.update('activity_review_meta', {'activated_at': day19 - 3600});
      store = ActivityStore(db);
    });

    tearDown(() async {
      await LocalDb.close();
      await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName),
      );
    });

    test(
      'supersedes unmatched pending workouts on dayId, preserves decided and other days, refreshes sport, keeps anti-shrink row',
      () async {
        final fpStart = day20;
        final keptStart = day20 + 7200;
        final confirmedStart = day20 + 14400;
        final discardedStart = day20 + 21600;
        final shrinkStart = day20 + 28800;
        final otherDayStart = day19;

        // Seed rows directly / via reconcile.
        final initial = await store.reconcile(ActivityKind.workout, [
          {
            'id': '2026-12-20:$fpStart',
            'date': '2026-12-20',
            'start_ts': fpStart,
            'end_ts': fpStart + 1800,
            'sport': 'detected',
          },
          {
            'id': '2026-12-20:$keptStart',
            'date': '2026-12-20',
            'start_ts': keptStart,
            'end_ts': keptStart + 1800,
            'sport': 'detected',
          },
          {
            'id': '2026-12-20:$confirmedStart',
            'date': '2026-12-20',
            'start_ts': confirmedStart,
            'end_ts': confirmedStart + 1800,
            'sport': 'running',
          },
          {
            'id': '2026-12-20:$discardedStart',
            'date': '2026-12-20',
            'start_ts': discardedStart,
            'end_ts': discardedStart + 1800,
            'sport': 'detected',
          },
          {
            'id': '2026-12-20:$shrinkStart',
            'date': '2026-12-20',
            'start_ts': shrinkStart,
            'end_ts': shrinkStart + 2400,
            'sport': 'detected',
          },
          {
            'id': '2026-12-19:$otherDayStart',
            'date': '2026-12-19',
            'start_ts': otherDayStart,
            'end_ts': otherDayStart + 1800,
            'sport': 'detected',
          },
        ]);
        expect(initial.length, 6);

        await db.update(
          'activity_suggestions',
          {'status': 'confirmed'},
          where: 'id = ?',
          whereArgs: ['2026-12-20:$confirmedStart'],
        );
        await db.update(
          'activity_suggestions',
          {'status': 'discarded'},
          where: 'id = ?',
          whereArgs: ['2026-12-20:$discardedStart'],
        );

        // Re-derive pass for 2026-12-20:
        // - fpStart is gone (false positive -> must become superseded)
        // - keptStart is re-detected with sport 'weight_training' (same start/end)
        // - shrinkStart is re-detected with shorter end_ts (anti-shrink keeps end_ts and status pending)
        await store.reconcile(
          ActivityKind.workout,
          [
            {
              'id': '2026-12-20:$keptStart',
              'date': '2026-12-20',
              'start_ts': keptStart,
              'end_ts': keptStart + 1800,
              'sport': 'weight_training',
            },
            {
              'id': '2026-12-20:$shrinkStart',
              'date': '2026-12-20',
              'start_ts': shrinkStart,
              'end_ts': shrinkStart + 1200,
              'sport': 'detected',
            },
          ],
          dayId: '2026-12-20',
        );

        final fp = (await store.get('2026-12-20:$fpStart'))!;
        expect(fp.status, ActivityReviewStatus.superseded);

        final kept = (await store.get('2026-12-20:$keptStart'))!;
        expect(kept.status, ActivityReviewStatus.pending);
        expect(kept.details['sport'], 'weight_training');
        expect(kept.revision, 1);

        final confirmed = (await store.get('2026-12-20:$confirmedStart'))!;
        expect(confirmed.status, ActivityReviewStatus.confirmed);

        final discarded = (await store.get('2026-12-20:$discardedStart'))!;
        expect(discarded.status, ActivityReviewStatus.discarded);

        final shrunk = (await store.get('2026-12-20:$shrinkStart'))!;
        expect(shrunk.status, ActivityReviewStatus.pending);
        expect(shrunk.endTs, shrinkStart + 2400);

        final other = (await store.get('2026-12-19:$otherDayStart'))!;
        expect(other.status, ActivityReviewStatus.pending);
      },
    );

    test(
      'stale-superseded workout is re-offered as pending when re-detected (same id and overlapping id), while confirmed/discarded stay protected',
      () async {
        final sameIdStart = day20 + 3600;
        final overlapStart = day20 + 10800;
        final confirmedStart = day20 + 18000;
        final discardedStart = day20 + 25200;

        await store.reconcile(ActivityKind.workout, [
          {
            'id': '2026-12-20:$sameIdStart',
            'date': '2026-12-20',
            'start_ts': sameIdStart,
            'end_ts': sameIdStart + 1800,
            'sport': 'detected',
          },
          {
            'id': '2026-12-20:$overlapStart',
            'date': '2026-12-20',
            'start_ts': overlapStart,
            'end_ts': overlapStart + 1800,
            'sport': 'detected',
          },
          {
            'id': '2026-12-20:$confirmedStart',
            'date': '2026-12-20',
            'start_ts': confirmedStart,
            'end_ts': confirmedStart + 1800,
            'sport': 'running',
          },
          {
            'id': '2026-12-20:$discardedStart',
            'date': '2026-12-20',
            'start_ts': discardedStart,
            'end_ts': discardedStart + 1800,
            'sport': 'detected',
          },
        ]);

        await db.update(
          'activity_suggestions',
          {'status': 'confirmed'},
          where: 'id = ?',
          whereArgs: ['2026-12-20:$confirmedStart'],
        );
        await db.update(
          'activity_suggestions',
          {'status': 'discarded'},
          where: 'id = ?',
          whereArgs: ['2026-12-20:$discardedStart'],
        );

        // First re-derive detects nothing -> unmatched pending rows retired.
        await store.reconcile(
          ActivityKind.workout,
          const [],
          dayId: '2026-12-20',
        );
        expect(
          (await store.get('2026-12-20:$sameIdStart'))!.status,
          ActivityReviewStatus.superseded,
        );
        expect(
          (await store.get('2026-12-20:$overlapStart'))!.status,
          ActivityReviewStatus.superseded,
        );
        expect(
          (await store.get('2026-12-20:$confirmedStart'))!.status,
          ActivityReviewStatus.confirmed,
        );
        expect(
          (await store.get('2026-12-20:$discardedStart'))!.status,
          ActivityReviewStatus.discarded,
        );

        // Later re-derive re-detects the same window (same id), an overlapping
        // window (different id), and the confirmed/discarded windows.
        final reoffered = await store.reconcile(
          ActivityKind.workout,
          [
            {
              'id': '2026-12-20:$sameIdStart',
              'date': '2026-12-20',
              'start_ts': sameIdStart,
              'end_ts': sameIdStart + 1800,
              'sport': 'weight_training',
            },
            {
              'id': '2026-12-20:${overlapStart + 60}',
              'date': '2026-12-20',
              'start_ts': overlapStart + 60,
              'end_ts': overlapStart + 1860,
              'sport': 'running',
            },
            {
              'id': '2026-12-20:$confirmedStart',
              'date': '2026-12-20',
              'start_ts': confirmedStart,
              'end_ts': confirmedStart + 1800,
              'sport': 'cycling',
            },
            {
              'id': '2026-12-20:$discardedStart',
              'date': '2026-12-20',
              'start_ts': discardedStart,
              'end_ts': discardedStart + 1800,
              'sport': 'cycling',
            },
          ],
          dayId: '2026-12-20',
        );

        expect(reoffered.map((s) => s.id).toSet(), {
          '2026-12-20:$sameIdStart',
          '2026-12-20:${overlapStart + 60}',
        });

        final sameRow = (await store.get('2026-12-20:$sameIdStart'))!;
        expect(sameRow.status, ActivityReviewStatus.pending);
        expect(sameRow.details['sport'], 'weight_training');
        expect(sameRow.revision, greaterThan(0));

        final overlapRow = (await store.get('2026-12-20:${overlapStart + 60}'))!;
        expect(overlapRow.status, ActivityReviewStatus.pending);
        expect(overlapRow.details['sport'], 'running');

        // Confirmed & discarded remain protected and untouched.
        final confirmed = (await store.get('2026-12-20:$confirmedStart'))!;
        expect(confirmed.status, ActivityReviewStatus.confirmed);
        expect(confirmed.details['sport'], 'running');

        final discarded = (await store.get('2026-12-20:$discardedStart'))!;
        expect(discarded.status, ActivityReviewStatus.discarded);
        expect(discarded.details['sport'], 'detected');
      },
    );
  });

  group('workoutReconcileDayId & hrValidAt guard', () {
    test('workoutReconcileDayId returns null when workoutDetectionRan is false', () {
      expect(
        DerivationEngine.workoutReconcileDayId(
          workoutDetectionRan: false,
          dayId: '2026-12-20',
        ),
        isNull,
      );
      expect(
        DerivationEngine.workoutReconcileDayId(
          workoutDetectionRan: true,
          dayId: '2026-12-20',
        ),
        '2026-12-20',
      );
    });

    test('hrValidAt == false seconds are excluded while null (absent) seconds are kept', () {
      const t0 = 1_766_200_000;
      Substrate makeWithValid(List<int> valid) {
        final n = valid.length;
        return Substrate(
          tsSec: [for (var i = 0; i < n; i++) t0 + i],
          hr: List<int>.filled(n, 85),
          rrTsMs: const [],
          rrMs: const [],
          ax: List<double>.filled(n, 0),
          ay: List<double>.filled(n, 0),
          az: List<double>.filled(n, 1),
          spo2Red: List<int>.filled(n, 0),
          spo2Ir: List<int>.filled(n, 0),
          skinTemp: List<int>.filled(n, 0),
          skinContact: List<int>.filled(n, 1),
          hrValid: valid,
          deviceFamily: 'gen5',
        );
      }

      // 60 seconds with null flag (-1) are kept -> detection runs.
      expect(
        DerivationEngine.workoutDetectionRanForTest(
          s: makeWithValid(List<int>.filled(60, -1)),
          rhr: 60,
        ),
        isTrue,
      );
      // 59 null + 10 false -> only 59 valid seconds (< 60) -> skipped.
      expect(
        DerivationEngine.workoutDetectionRanForTest(
          s: makeWithValid([
            ...List<int>.filled(59, -1),
            ...List<int>.filled(10, 0),
          ]),
          rhr: 60,
        ),
        isFalse,
      );
      // 60 valid (1) + 10 false (0) -> 60 valid seconds -> detection runs.
      expect(
        DerivationEngine.workoutDetectionRanForTest(
          s: makeWithValid([
            ...List<int>.filled(60, 1),
            ...List<int>.filled(10, 0),
          ]),
          rhr: 60,
        ),
        isTrue,
      );
    });

    test('workoutSkinTempCFromSubstrate tolerates shorter skinTemp array', () {
      const t0 = 1_766_200_000;
      final s = Substrate(
        tsSec: const [t0, t0 + 1, t0 + 2],
        hr: const [65, 65, 65],
        rrTsMs: const [],
        rrMs: const [],
        ax: const [0, 0, 0],
        ay: const [0, 0, 0],
        az: const [1, 1, 1],
        spo2Red: const [0, 0, 0],
        spo2Ir: const [0, 0, 0],
        skinTemp: const [3345],
        skinContact: const [1, 1, 1],
        deviceFamily: 'gen5',
      );
      final temps = workoutSkinTempCFromSubstrate(s);
      expect(temps, isNotNull);
      expect(temps!.single.tempC, closeTo(33.45, 1e-9));
    });
  });
}

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/gestures/device_action.dart';
import 'package:openstrap_edge/gestures/gesture_dispatcher.dart';
import 'package:openstrap_edge/gestures/gesture_settings.dart';

const int _doubleTap = 14;
const int _strapAlarmExecuted = 57;
const int _appAlarmExecuted = 58;
const int _hapticsFired = 60;
const int _hapticsTerminated = 100;

void main() {
  late DateTime now;
  late DateTime Function() originalNow;
  late List<String> logs;
  late int workoutToggles;
  late GestureDispatcher dispatcher;

  int nowSec() => now.millisecondsSinceEpoch ~/ 1000;
  void advance(Duration d) => now = now.add(d);

  setUp(() {
    now = DateTime(2026, 12, 27, 6, 0, 0);
    originalNow = GestureDispatcher.now;
    GestureDispatcher.now = () => now;
    logs = [];
    workoutToggles = 0;
    dispatcher = GestureDispatcher(
      settings: GestureSettings()..doubleTap = DeviceAction.workoutToggle,
      log: logs.add,
      onWorkoutToggle: () async => workoutToggles++,
    );
  });

  tearDown(() {
    GestureDispatcher.now = originalNow;
  });

  test('57 / 60 followed 10s later by 14 is suppressed', () {
    dispatcher.onEvent(_strapAlarmExecuted, nowSec(), '');
    dispatcher.onEvent(_hapticsFired, nowSec(), '');

    advance(const Duration(seconds: 10));
    dispatcher.onEvent(_doubleTap, nowSec(), '');

    expect(workoutToggles, 0);
    expect(
      logs,
      contains('[gesture] suppressing double-tap during alarm/haptics'),
    );
  });

  test('57 / 60 followed 91s later by 14 is suppressed', () {
    dispatcher.onEvent(_strapAlarmExecuted, nowSec(), '');
    dispatcher.onEvent(_hapticsFired, nowSec(), '');

    advance(const Duration(seconds: 91));
    dispatcher.onEvent(_doubleTap, nowSec(), '');

    expect(workoutToggles, 0);
    expect(
      logs,
      contains('[gesture] suppressing double-tap during alarm/haptics'),
    );
  });

  test('58 (app-driven alarm) followed 5s later by 14 is suppressed', () {
    dispatcher.onEvent(_appAlarmExecuted, nowSec(), '');

    advance(const Duration(seconds: 5));
    dispatcher.onEvent(_doubleTap, nowSec(), '');

    expect(workoutToggles, 0);
    expect(
      logs,
      contains('[gesture] suppressing double-tap during alarm/haptics'),
    );
  });

  test('100 arriving 1s before 14 suppresses the double-tap', () {
    dispatcher.onEvent(_hapticsTerminated, nowSec(), '');

    advance(const Duration(seconds: 1));
    dispatcher.onEvent(_doubleTap, nowSec(), '');

    expect(workoutToggles, 0);
    expect(
      logs,
      contains('[gesture] suppressing double-tap during alarm/haptics'),
    );
  });

  test('100 arriving 10s before 14 allows the double-tap', () {
    dispatcher.onEvent(_hapticsTerminated, nowSec(), '');

    advance(const Duration(seconds: 10));
    dispatcher.onEvent(_doubleTap, nowSec(), '');

    expect(workoutToggles, 1);
  });

  test('57 followed by 100 then 10s later 14 is allowed', () {
    dispatcher.onEvent(_strapAlarmExecuted, nowSec(), '');
    advance(const Duration(seconds: 3));
    dispatcher.onEvent(_hapticsTerminated, nowSec(), '');

    advance(const Duration(seconds: 10));
    dispatcher.onEvent(_doubleTap, nowSec(), '');

    expect(workoutToggles, 1);
  });

  test('57 with no 100 allows 14 after 125s', () {
    dispatcher.onEvent(_strapAlarmExecuted, nowSec(), '');

    advance(const Duration(seconds: 125));
    dispatcher.onEvent(_doubleTap, nowSec(), '');

    expect(workoutToggles, 1);
  });

  test('stale 57 / 60 (600s old) does not suppress a fresh 14', () {
    dispatcher.onEvent(_strapAlarmExecuted, nowSec() - 600, '');
    dispatcher.onEvent(_hapticsFired, nowSec() - 600, '');

    dispatcher.onEvent(_doubleTap, nowSec(), '');

    expect(workoutToggles, 1);
  });

  test('stale 100 (600s old) does not clear active suppression or arm grace', () {
    dispatcher.onEvent(_strapAlarmExecuted, nowSec(), '');
    advance(const Duration(seconds: 2));
    dispatcher.onEvent(_hapticsTerminated, nowSec() - 600, '');

    advance(const Duration(seconds: 10));
    dispatcher.onEvent(_doubleTap, nowSec(), '');

    expect(workoutToggles, 0);
    expect(
      logs,
      contains('[gesture] suppressing double-tap during alarm/haptics'),
    );
  });

  test('normal 14 with no alarm or haptics is allowed', () {
    dispatcher.onEvent(_doubleTap, nowSec(), '');

    expect(workoutToggles, 1);
  });

  test('suppressed 14 does not advance the debounce window', () {
    dispatcher.onEvent(_hapticsTerminated, nowSec(), '');

    advance(const Duration(seconds: 4));
    dispatcher.onEvent(_doubleTap, nowSec(), '');
    expect(workoutToggles, 0);

    // Only 1s after the suppressed tap (5s after 100): must still fire.
    advance(const Duration(seconds: 1));
    dispatcher.onEvent(_doubleTap, nowSec(), '');
    expect(workoutToggles, 1);
  });
}

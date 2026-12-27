// gesture_dispatcher.dart — turns a live band event into an action, with the guards
// that keep it safe. Wired ONLY into the foreground/live event path (AppState), never
// the headless drain (background_sync persists events but must not replay them).
//
// Three guards do the real work:
//  • Recency — a double-tap drained from the band's flash carries an OLD timestamp;
//    we refuse to act on anything that didn't happen in the last few seconds, so a
//    sync catch-up can't fire play/pause for a tap from this morning. (Only applies
//    when the band ts is plausible; a bogus RTC falls through to the debounce alone.)
//  • Alarm/haptics suppression — dismissing a running alarm double-taps the band,
//    which can arrive well after the alarm started (observed up to 91 s) and right
//    before or after haptics termination.
//  • Debounce — the band can emit the event more than once per physical tap.

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'device_action.dart';
import 'gesture_settings.dart';
import '../platform/device_actions.dart';

class GestureDispatcher {
  final GestureSettings settings;
  final void Function(String line)? log;

  /// In-app action handlers (supplied by AppState). Native actions go to the
  /// platform channel instead.
  final Future<void> Function()? onMarkMoment;
  final Future<void> Function()? onWorkoutToggle;
  final Future<void> Function()? onLogWater;

  GestureDispatcher({
    required this.settings,
    this.log,
    this.onMarkMoment,
    this.onWorkoutToggle,
    this.onLogWater,
  });

  static const int _doubleTapEventId = 14; // EventId.doubleTap
  static const int _strapAlarmExecutedEventId = 57; // EventId.strapDrivenAlarmExecuted
  static const int _appAlarmExecutedEventId = 58; // EventId.appDrivenAlarmExecuted
  static const int _hapticsFiredEventId = 60; // EventId.hapticsFired
  static const int _hapticsTerminatedEventId = 100; // EventId.hapticsTerminated
  static const int _recencyWindowSec = 6; // older than this = a drained/historical tap
  static const int _plausibleAgeCapSec = 86400; // ignore the recency check if ts looks bogus
  static const int _debounceMs = 2000;
  static const int _activeHapticsSuppressSec = 120; // covers observed 91 s alarm->dismiss delay
  static const int _activeHapticsSuppressMs = _activeHapticsSuppressSec * 1000;
  static const int _postHapticsGraceMs = 5 * 1000; // covers 14 arriving right after 100

  /// The wall clock the recency window and the debounce read. Tests only.
  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  int _lastFiredMs = 0;
  int _lastHapticStartMs = 0;
  int _hapticsTerminatedAtMs = 0;

  // Stale only when the ts is plausibly a real (recent-ish but past) historical
  // record. A wildly-off ts from an unset RTC is treated as "can't tell" → allow,
  // and rely on debounce + the live-only wiring.
  bool _isStale(int tsEpoch, int nowSec, int maxAgeSec) {
    final age = nowSec - tsEpoch;
    return tsEpoch > 0 && age > maxAgeSec && age < _plausibleAgeCapSec;
  }

  /// Feed every live event here (id, band timestamp seconds, raw hex). Cheap to call
  /// for non-gesture events — it returns immediately.
  void onEvent(int eventId, int tsEpoch, String hex) {
    if (eventId == _strapAlarmExecutedEventId ||
        eventId == _appAlarmExecutedEventId ||
        eventId == _hapticsFiredEventId) {
      final nowMs = now().millisecondsSinceEpoch;
      if (!_isStale(tsEpoch, nowMs ~/ 1000, _activeHapticsSuppressSec)) {
        _lastHapticStartMs = nowMs;
      }
      return;
    }
    if (eventId == _hapticsTerminatedEventId) {
      final nowMs = now().millisecondsSinceEpoch;
      if (!_isStale(tsEpoch, nowMs ~/ 1000, _activeHapticsSuppressSec)) {
        _lastHapticStartMs = 0;
        _hapticsTerminatedAtMs = nowMs;
      }
      return;
    }
    if (eventId != _doubleTapEventId) return;
    final action = settings.doubleTap;
    if (action == DeviceAction.none) return;

    final nowMs = now().millisecondsSinceEpoch;
    final nowSec = nowMs ~/ 1000;
    if (_isStale(tsEpoch, nowSec, _recencyWindowSec)) {
      final age = nowSec - tsEpoch;
      log?.call('[gesture] ignoring stale double-tap (${age}s old)');
      return;
    }

    final activeHaptics = _lastHapticStartMs > 0 &&
        nowMs >= _lastHapticStartMs &&
        nowMs - _lastHapticStartMs < _activeHapticsSuppressMs;
    final postHapticsGrace = _hapticsTerminatedAtMs > 0 &&
        nowMs >= _hapticsTerminatedAtMs &&
        nowMs - _hapticsTerminatedAtMs < _postHapticsGraceMs;
    if (activeHaptics || postHapticsGrace) {
      log?.call('[gesture] suppressing double-tap during alarm/haptics');
      return;
    }

    if (nowMs - _lastFiredMs < _debounceMs) return;
    _lastFiredMs = nowMs;

    log?.call('[gesture] double-tap → ${action.id}');
    if (action.isInApp) {
      switch (action) {
        case DeviceAction.markMoment:
          onMarkMoment?.call();
          break;
        case DeviceAction.workoutToggle:
          onWorkoutToggle?.call();
          break;
        case DeviceAction.logWater:
          onLogWater?.call();
          break;
        default:
          // isInApp said yes and there is no case for it — an action that is
          // offered in the picker and then does nothing, which is the exact
          // failure the picker exists to end. Say so rather than return quietly.
          log?.call('[gesture] ${action.id} is in-app with no handler');
          break;
      }
      return;
    }
    DeviceActions.perform(action.id).then((ok) {
      if (!ok) log?.call('[gesture] ${action.id} failed on the device');
    });
  }
}

import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/manual_session.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/l10n/display_text.dart';
import 'package:openstrap_edge/models/activity_suggestion.dart';
import 'package:openstrap_edge/notify/notification_event.dart';
import 'package:openstrap_edge/notify/notification_service.dart';
import 'package:openstrap_edge/notify/tap_router.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/theme/theme_controller.dart';
import 'package:openstrap_edge/ui2/activity/catalogue.dart';
import 'package:openstrap_edge/ui2/activity/summary.dart';
import 'package:openstrap_edge/ui2/screens/detected_activities.dart';
import 'package:openstrap_edge/ui2/screens/log_workout.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _CaptureRepo extends LocalRepository {
  _CaptureRepo({this.items = const []});

  List<ActivitySuggestion> items;
  ActivitySuggestion? confirmedSuggestion;
  String? confirmedType;
  List<Map<String, Object?>>? confirmedSets;

  @override
  Future<List<ActivitySuggestion>> pendingActivities() async => items.toList();

  @override
  Future<int> pendingActivityCount() async => items.length;

  @override
  Future<List<SessionSpan>> savedSessionSpans() async => const [];

  @override
  Future<void> confirmActivity(
    ActivitySuggestion suggestion, {
    int? startTs,
    int? endTs,
    String? workoutType,
    List<ActivitySuggestion> mergeWith = const [],
    List<Map<String, Object?>>? strengthSets,
  }) async {
    confirmedSuggestion = suggestion;
    confirmedType = workoutType;
    confirmedSets = strengthSets;
  }
}

Future<void> _pumpApp(
  WidgetTester t, {
  required Widget home,
  required LocalRepository repo,
}) async {
  t.view.physicalSize = const Size(390 * 3, 2400 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);

  final app = AppState.forTesting();
  addTearDown(app.dispose);
  app.repo = repo;

  await t.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<AppState>.value(value: app),
        ChangeNotifierProvider<ThemeController>(
          create: (_) =>
              ThemeController.seed(AppThemeChoice.light, Brightness.light),
        ),
      ],
      child: MaterialApp(
        theme: buildTheme(Brightness.light),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: home,
      ),
    ),
  );
  await t.pumpAndSettle();
}

ActivitySuggestion _workoutSuggestion({
  String id = 'w1',
  String sport = 'weight_training',
}) =>
    ActivitySuggestion(
      id: id,
      kind: ActivityKind.workout,
      startTs: 1787157000,
      endTs: 1787157000 + 48 * 60,
      revision: 1,
      details: {'sport': sport},
    );

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({'notify_auto_detect': false});
    await Prefs.ensureLoaded();
  });

  test('localizedNotificationText formats possible workout and action labels',
      () {
    const body = 'Possible Weight training (48 min)';
    // Repo invariant (notification_number_bodies_l10n_test.dart): English passes
    // through untouched; non-English locales compose catalogueName + duration.
    final en = lookupAppLocalizations(const Locale('en'));
    expect(localizedNotificationText(en, body), body);
    expect(localizedNotificationText(en, 'Review'), 'Review');
    expect(localizedNotificationText(en, 'Change sport'), 'Change sport');

    for (final code in ['de', 'es', 'ru']) {
      final l = lookupAppLocalizations(Locale(code));
      final formatted = localizedNotificationText(l, body);
      expect(
        formatted,
        '${catalogueName(l, 'Weight training')} · ${l.activityLengthMinutes(48)}',
        reason: code,
      );
      expect(formatted, isNot(body), reason: code);
      expect(localizedNotificationText(l, 'Review'), l.activityReview,
          reason: code);
      expect(localizedNotificationText(l, 'Change sport'), l.activityChangeSport,
          reason: code);
    }

    // Unknown activity falls back to activityPossibleWorkout.
    final de = lookupAppLocalizations(const Locale('de'));
    expect(
      localizedNotificationText(de, 'Possible workout (32 min)'),
      '${de.activityPossibleWorkout} · ${de.activityLengthMinutes(32)}',
    );
  });

  test('NotificationActionSpec defaults empty on NotificationEvent and routeAction preserves OS gate',
      () {
    const route = '/activities/review?id=w1&kind=workout&action=edit';
    expect(routeAction(route), 'edit');
    expect(routePath(route), kRouteDetectedActivities);
    expect(routeId(route), 'w1');
    expect(routeAction('/activities/review?id=w1&kind=workout'), isNull);

    const plain = NotificationEvent(
      dedupeKey: '2026-12-26:activity:w0',
      category: NotifCategory.reminders,
      title: 'Did you work out?',
      body: 'Possible Weight training (48 min)',
      date: '2026-12-26',
      route: route,
    );
    expect(plain.actions, isEmpty);
    expect(classOf(plain), NotifClass.prompt);

    const withActions = NotificationEvent(
      dedupeKey: '2026-12-26:activity:w1',
      category: NotifCategory.reminders,
      title: 'Did you work out?',
      body: 'Possible Weight training (48 min)',
      date: '2026-12-26',
      route: route,
      actions: [
        NotificationActionSpec(id: 'review', label: 'Review'),
        NotificationActionSpec(id: 'change_sport', label: 'Change sport'),
      ],
    );
    expect(withActions.actions.map((a) => a.id).toList(),
        ['review', 'change_sport']);
    expect(classOf(withActions), NotifClass.prompt);
  });

  test('supportsStrengthSets covers strength and hybrid functional activities only',
      () {
    for (final name in [
      'Weight training',
      'Powerlifting',
      'CrossFit',
      'Kettlebell',
      'Circuit training',
    ]) {
      expect(supportsStrengthSets(activityByName(name)!), isTrue, reason: name);
    }
    for (final name in ['Running', 'Cycling', 'Walking']) {
      expect(supportsStrengthSets(activityByName(name)!), isFalse, reason: name);
    }
  });

  testWidgets(
      'DetectedActivitiesScreen shows sport badge and auto-opens LogWorkout when autoEdit is true',
      (t) async {
    final s = _workoutSuggestion(id: 'w1', sport: 'weight_training');
    final repo = _CaptureRepo(items: [s]);

    await _pumpApp(
      t,
      home: const DetectedActivitiesScreen(focusId: 'w1', autoEdit: true),
      repo: repo,
    );

    // Underlying proposal card keeps 'Possible workout' and shows the sport badge.
    expect(find.text('Possible workout', skipOffstage: false), findsOneWidget);
    expect(find.text('Weight training', skipOffstage: false), findsWidgets);
    // autoEdit pushed LogWorkout for w1.
    expect(find.byType(LogWorkout), findsOneWidget);
  });

  testWidgets(
      'LogWorkout passes workoutType and non-empty strengthSets to confirmActivity',
      (t) async {
    final s = _workoutSuggestion(id: 'w1', sport: 'weight_training');
    final repo = _CaptureRepo(items: [s]);

    await _pumpApp(
      t,
      home: LogWorkout(
        suggestion: s,
        start: DateTime.fromMillisecondsSinceEpoch(s.startTs * 1000),
        end: DateTime.fromMillisecondsSinceEpoch(s.endTs * 1000),
        activity: activityByName('CrossFit'),
        title: 'Edit workout',
      ),
      repo: repo,
    );

    // Open exercise picker via Add exercise / Choose exercise button.
    final pickBtn = find.text('Choose exercise');
    expect(pickBtn, findsOneWidget);
    await t.tap(pickBtn);
    await t.pumpAndSettle();

    // Pick first exercise visible in the picker (e.g. Bench press or Back squat).
    await t.tap(find.text('Bench press').first);
    await t.pumpAndSettle();

    // Add a set if not already auto-added.
    if (find.text('Log set').evaluate().isNotEmpty) {
      await t.tap(find.text('Log set').first);
      await t.pumpAndSettle();
    }

    await t.tap(find.text('Save and confirm'));
    await t.pumpAndSettle();

    expect(repo.confirmedSuggestion?.id, 'w1');
    expect(repo.confirmedType, 'crossfit');
    expect(repo.confirmedSets, isNotNull);
    expect(repo.confirmedSets, isNotEmpty);
    expect(repo.confirmedSets!.first['exercise_key'], isA<String>());
  });

  testWidgets(
      'ActivitySummary on saved CrossFit and Weight training sessions with 0 sets shows Add exercise',
      (t) async {
    for (final sport in ['CrossFit', 'Weight training']) {
      final result = ActivityResult(
        activityByName(sport)!,
        sessionId: 'suggestion:w-$sport',
        start: DateTime(2026, 12, 26, 10),
        duration: const Duration(minutes: 45),
      );
      await _pumpApp(
        t,
        home: ActivitySummary(result, weightKg: 75),
        repo: _CaptureRepo(),
      );
      expect(find.text('Add exercise'), findsWidgets, reason: sport);
    }
  });

  test('NotificationService.routeFromResponse appends action=edit for change_sport',
      () {
    const payload = '/activities/review?id=w1&kind=workout';
    final editRoute = NotificationService.routeFromResponse(
      const NotificationResponse(
        notificationResponseType:
            NotificationResponseType.selectedNotificationAction,
        actionId: 'change_sport',
        payload: payload,
      ),
    );
    expect(editRoute, isNotNull);
    expect(routePath(editRoute!), kRouteDetectedActivities);
    expect(routeId(editRoute), 'w1');
    expect(routeAction(editRoute), 'edit');

    final reviewRoute = NotificationService.routeFromResponse(
      const NotificationResponse(
        notificationResponseType:
            NotificationResponseType.selectedNotificationAction,
        actionId: 'review',
        payload: payload,
      ),
    );
    expect(reviewRoute, payload);
    expect(routeAction(reviewRoute!), isNull);

    expect(NotificationService.routeFromResponse(null), isNull);
    expect(
      NotificationService.routeFromResponse(
        const NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotification,
          payload: '',
        ),
      ),
      isNull,
    );
  });

  testWidgets('LogWorkout hides strength section in retime mode', (t) async {
    final start = DateTime(2026, 12, 26, 10);
    await _pumpApp(
      t,
      home: LogWorkout(
        sessionId: 's1',
        start: start,
        end: start.add(const Duration(minutes: 45)),
        activity: activityByName('Weight training'),
      ),
      repo: _CaptureRepo(),
    );

    expect(find.text('Choose exercise'), findsNothing);
    expect(find.text('Add exercise'), findsNothing);
    expect(find.text('Log set'), findsNothing);
  });

  testWidgets(
      'LogWorkout passes null strengthSets after switching from Weight training to Running',
      (t) async {
    final s = _workoutSuggestion(id: 'w1', sport: 'weight_training');
    final repo = _CaptureRepo(items: [s]);

    await _pumpApp(
      t,
      home: LogWorkout(
        suggestion: s,
        start: DateTime.fromMillisecondsSinceEpoch(s.startTs * 1000),
        end: DateTime.fromMillisecondsSinceEpoch(s.endTs * 1000),
        activity: activityByName('Weight training'),
        title: 'Edit workout',
      ),
      repo: repo,
    );

    await t.tap(find.text('Choose exercise'));
    await t.pumpAndSettle();
    await t.tap(find.text('Bench press').first);
    await t.pumpAndSettle();
    expect(find.text('Log set'), findsOneWidget);

    // Switch sport to Running (does not support strength sets).
    await t.tap(find.text('Activity'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), 'Running');
    await t.pumpAndSettle();
    await t.tap(find.text('Running').last);
    await t.pumpAndSettle();

    expect(find.text('Choose exercise'), findsNothing);
    expect(find.text('Add exercise'), findsNothing);

    await t.tap(find.text('Save and confirm'));
    await t.pumpAndSettle();

    expect(repo.confirmedSuggestion?.id, 'w1');
    expect(repo.confirmedType, 'running');
    expect(repo.confirmedSets, isNull);
  });
}

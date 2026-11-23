import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jotes/models/note.dart';
import 'package:jotes/models/repeat_rule.dart';
import 'package:jotes/services/background_sync_service.dart';
import 'package:jotes/services/db_service.dart';
import 'package:jotes/services/notification_service.dart';
import 'package:jotes/services/snooze_settings.dart';
import 'package:sembast/sembast_memory.dart';
import 'package:shared_preferences/shared_preferences.dart';

NotificationResponse _actionResponse({String? payload, String? actionId}) =>
    NotificationResponse(
      notificationResponseType:
          NotificationResponseType.selectedNotificationAction,
      payload: payload,
      actionId: actionId,
    );

Note _note({
  required String id,
  DateTime? reminderAt,
  bool reminderResolved = false,
  RepeatRule? repeatRule,
}) {
  final now = DateTime.now();
  return Note(
    id: id,
    title: 'Title',
    body: 'Body',
    reminderAt: reminderAt,
    created: now,
    updated: now,
    reminderResolved: reminderResolved,
    repeatRule: repeatRule,
  );
}

void main() {
  setUpAll(() {
    DbService.instance.debugFactory = databaseFactoryMemory;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final existing = await DbService.instance.getAll();
    for (final note in existing) {
      await DbService.instance.delete(note.id);
    }
  });

  tearDown(() {
    NotificationService.instance.debugOnShow = null;
    NotificationService.instance.debugOnSchedule = null;
    NotificationService.instance.debugOnCancel = null;
    NotificationService.instance.debugActiveNotificationIds = null;
    BackgroundSyncService.instance.debugEnqueue = null;
  });

  group('reconcile', () {
    test('does nothing when neither reminderAt nor reminderResolved '
        'changed - an unrelated edit (title/body/color) must not touch '
        'notifications at all', () async {
      final cancelled = <int>[];
      NotificationService.instance.debugOnCancel = cancelled.add;
      final scheduled = <Note>[];
      NotificationService.instance.debugOnSchedule = scheduled.add;
      final reminderAt = DateTime.now().add(const Duration(hours: 1));
      final previous = _note(id: 'unchanged', reminderAt: reminderAt);
      final next = previous.copyWith(title: 'New title');

      final error = await NotificationService.instance.reconcile(
        previous,
        next,
      );

      expect(error, isNull);
      expect(cancelled, isEmpty);
      expect(scheduled, isEmpty);
    });

    test('cancels and reschedules when reminderAt changed', () async {
      final cancelled = <int>[];
      NotificationService.instance.debugOnCancel = cancelled.add;
      final scheduled = <Note>[];
      NotificationService.instance.debugOnSchedule = scheduled.add;
      final previous = _note(
        id: 'changed-time',
        reminderAt: DateTime.now().add(const Duration(hours: 1)),
      );
      final next = previous.copyWith(
        reminderAt: DateTime.now().add(const Duration(hours: 2)),
      );

      await NotificationService.instance.reconcile(previous, next);

      expect(cancelled, [next.notificationId]);
      expect(scheduled, hasLength(1));
      expect(scheduled.single.id, 'changed-time');
    });

    test('cancels and reschedules for a brand-new note (no previous copy) '
        'with a future reminder', () async {
      final cancelled = <int>[];
      NotificationService.instance.debugOnCancel = cancelled.add;
      final scheduled = <Note>[];
      NotificationService.instance.debugOnSchedule = scheduled.add;
      final next = _note(
        id: 'brand-new',
        reminderAt: DateTime.now().add(const Duration(hours: 1)),
      );

      await NotificationService.instance.reconcile(null, next);

      expect(cancelled, [next.notificationId]);
      expect(scheduled, hasLength(1));
    });

    test('cancels but does not reschedule when only reminderResolved '
        'changed (Dismiss/Snooze on an already-overdue reminder)', () async {
      final cancelled = <int>[];
      NotificationService.instance.debugOnCancel = cancelled.add;
      final scheduled = <Note>[];
      NotificationService.instance.debugOnSchedule = scheduled.add;
      final reminderAt = DateTime.now().subtract(const Duration(hours: 1));
      final previous = _note(id: 'dismissed', reminderAt: reminderAt);
      final next = previous.copyWith(reminderResolved: true);

      await NotificationService.instance.reconcile(previous, next);

      expect(cancelled, [next.notificationId]);
      expect(scheduled, isEmpty);
    });

    test('cancels but does not reschedule when reminderAt was cleared',
        () async {
      final cancelled = <int>[];
      NotificationService.instance.debugOnCancel = cancelled.add;
      final scheduled = <Note>[];
      NotificationService.instance.debugOnSchedule = scheduled.add;
      final previous = _note(
        id: 'cleared',
        reminderAt: DateTime.now().add(const Duration(hours: 1)),
      );
      final next = previous.copyWith(reminderAt: null);

      await NotificationService.instance.reconcile(previous, next);

      expect(cancelled, [next.notificationId]);
      expect(scheduled, isEmpty);
    });

    test('returns the scheduling error without throwing, same contract as '
        'schedule() itself', () async {
      NotificationService.instance.debugOnSchedule = (_) {
        throw Exception('boom');
      };
      final previous = _note(id: 'will-fail');
      final next = previous.copyWith(
        reminderAt: DateTime.now().add(const Duration(hours: 1)),
      );

      final error = await NotificationService.instance.reconcile(
        previous,
        next,
      );

      expect(error, contains('boom'));
    });
  });

  group('restoreUnresolvedReminders', () {
    test('(re)shows an overdue note that has not been resolved', () async {
      final shown = <String>[];
      NotificationService.instance.debugOnShow = (note) => shown.add(note.id);
      await DbService.instance.upsert(
        _note(
          id: 'unresolved-overdue',
          reminderAt: DateTime.now().subtract(const Duration(minutes: 5)),
        ),
      );

      await NotificationService.instance.restoreUnresolvedReminders();

      expect(shown, contains('unresolved-overdue'));
    });

    test('does not show an overdue note the user already resolved', () async {
      final shown = <String>[];
      NotificationService.instance.debugOnShow = (note) => shown.add(note.id);
      await DbService.instance.upsert(
        _note(
          id: 'resolved-overdue',
          reminderAt: DateTime.now().subtract(const Duration(minutes: 5)),
          reminderResolved: true,
        ),
      );

      await NotificationService.instance.restoreUnresolvedReminders();

      expect(shown, isNot(contains('resolved-overdue')));
    });

    test(
      'does not show a note whose reminder is still in the future',
      () async {
        final shown = <String>[];
        NotificationService.instance.debugOnShow = (note) => shown.add(note.id);
        await DbService.instance.upsert(
          _note(
            id: 'future-reminder',
            reminderAt: DateTime.now().add(const Duration(hours: 1)),
          ),
        );

        await NotificationService.instance.restoreUnresolvedReminders();

        expect(shown, isNot(contains('future-reminder')));
      },
    );

    test('does not show a note with no reminder at all', () async {
      final shown = <String>[];
      NotificationService.instance.debugOnShow = (note) => shown.add(note.id);
      await DbService.instance.upsert(_note(id: 'no-reminder'));

      await NotificationService.instance.restoreUnresolvedReminders();

      expect(shown, isEmpty);
    });

    test('does not re-show (and thus re-alert) an overdue reminder that is '
        'already showing in the tray - so a normal app-open leaves a still-'
        'visible notification alone, unlike a post-reboot open where the tray '
        'is empty', () async {
      final shown = <String>[];
      NotificationService.instance.debugOnShow = (note) => shown.add(note.id);
      final note = _note(
        id: 'already-showing',
        reminderAt: DateTime.now().subtract(const Duration(minutes: 5)),
      );
      await DbService.instance.upsert(note);
      // Pretend this note's notification is currently in the tray.
      NotificationService.instance.debugActiveNotificationIds = () async => {
        note.notificationId,
      };

      await NotificationService.instance.restoreUnresolvedReminders();

      expect(shown, isEmpty);
    });

    test(
      'still shows an unresolved overdue reminder that is NOT currently '
      'in the tray (the post-reboot case, where the tray was wiped)',
      () async {
        final shown = <String>[];
        NotificationService.instance.debugOnShow = (note) => shown.add(note.id);
        await DbService.instance.upsert(
          _note(
            id: 'wiped-from-tray',
            reminderAt: DateTime.now().subtract(const Duration(minutes: 5)),
          ),
        );
        // Tray reports nothing active - as after a reboot.
        NotificationService.instance.debugActiveNotificationIds = () async =>
            <int>{};

        await NotificationService.instance.restoreUnresolvedReminders();

        expect(shown, contains('wiped-from-tray'));
      },
    );

    test(
      '(re)shows an overdue *repeating* reminder exactly like a '
      'non-repeating one, rather than silently rolling it forward to '
      'tomorrow just because time passed - a repeating reminder only '
      'advances via an explicit Dismiss (see noteAfterDismiss in '
      'note.dart), never on its own',
      () async {
        final shown = <String>[];
        NotificationService.instance.debugOnShow = (note) =>
            shown.add(note.id);
        await DbService.instance.upsert(
          _note(
            id: 'overdue-repeating-restore',
            reminderAt: DateTime.now().subtract(const Duration(minutes: 5)),
            repeatRule: RepeatRule.preset(RepeatFrequency.daily),
          ),
        );

        await NotificationService.instance.restoreUnresolvedReminders();

        final stored = await DbService.instance.getById(
          'overdue-repeating-restore',
        );
        expect(shown, contains('overdue-repeating-restore'));
        expect(stored!.reminderAt!.isBefore(DateTime.now()), isTrue);
        expect(stored.repeatOccurrenceNumber, 1);
      },
    );
  });

  group('handleBackgroundReminderAction', () {
    test('Dismiss cancels the tray notification, persists '
        'reminderResolved on the note itself, and enqueues a '
        'BackgroundSyncService push - not an inline PbService push, which '
        'this isolate has no guarantee it survives long enough to finish '
        '(see BackgroundSyncService\'s own doc comment)', () async {
      final cancelled = <int>[];
      NotificationService.instance.debugOnCancel = cancelled.add;
      var enqueued = 0;
      BackgroundSyncService.instance.debugEnqueue = () async {
        enqueued++;
      };
      final note = _note(
        id: 'dismiss-me',
        reminderAt: DateTime.now().add(const Duration(hours: 1)),
      );
      await DbService.instance.upsert(note);

      await handleBackgroundReminderAction(
        _actionResponse(payload: 'dismiss-me', actionId: 'dismiss'),
      );

      expect(cancelled, [note.notificationId]);
      expect(enqueued, 1);
      final stored = await DbService.instance.getById('dismiss-me');
      expect(stored!.reminderResolved, isTrue);
      expect(
        stored.reminderAt!.millisecondsSinceEpoch,
        note.reminderAt!.millisecondsSinceEpoch,
      );
      expect(stored.reminderHandledAt, isNotNull);
    });

    test('Dismiss for a repeating reminder rolls reminderAt forward to its '
        'next occurrence, reschedules it, and leaves reminderResolved '
        'false for the fresh cycle - instead of just marking it resolved',
        () async {
      final cancelled = <int>[];
      NotificationService.instance.debugOnCancel = cancelled.add;
      final scheduled = <Note>[];
      NotificationService.instance.debugOnSchedule = scheduled.add;
      var enqueued = 0;
      BackgroundSyncService.instance.debugEnqueue = () async {
        enqueued++;
      };
      final reminderAt = DateTime.now().add(const Duration(hours: 1));
      final note = _note(
        id: 'dismiss-repeating',
        reminderAt: reminderAt,
        repeatRule: RepeatRule.preset(RepeatFrequency.daily),
      );
      await DbService.instance.upsert(note);

      await handleBackgroundReminderAction(
        _actionResponse(payload: 'dismiss-repeating', actionId: 'dismiss'),
      );

      expect(cancelled, [note.notificationId]);
      expect(enqueued, 1);
      final stored = await DbService.instance.getById('dismiss-repeating');
      expect(stored!.reminderResolved, isFalse);
      // Not reminderAt.add(Duration(days: 1)) - nextRuleOccurrence
      // reconstructs the next occurrence from explicit date fields (DST-
      // safe; see repeat_rule.dart), which also means it carries only
      // minute precision forward, not reminderAt's own seconds/
      // milliseconds.
      final expected = DateTime(
        reminderAt.year,
        reminderAt.month,
        reminderAt.day + 1,
        reminderAt.hour,
        reminderAt.minute,
      );
      expect(
        stored.reminderAt!.millisecondsSinceEpoch,
        expected.millisecondsSinceEpoch,
      );
      expect(scheduled, hasLength(1));
      expect(scheduled.single.id, 'dismiss-repeating');
    });

    test('Dismiss for a note that has since been deleted is a harmless '
        'no-op - nothing to cancel, persist resolved state onto, or '
        'enqueue a sync for', () async {
      final cancelled = <int>[];
      NotificationService.instance.debugOnCancel = cancelled.add;
      var enqueued = 0;
      BackgroundSyncService.instance.debugEnqueue = () async {
        enqueued++;
      };

      await expectLater(
        handleBackgroundReminderAction(
          _actionResponse(payload: 'already-deleted', actionId: 'dismiss'),
        ),
        completes,
      );

      expect(cancelled, isEmpty);
      expect(enqueued, 0);
      expect(await DbService.instance.getById('already-deleted'), isNull);
    });

    test("Snooze cancels the tray notification, updates the note's "
        "reminderAt using the default snooze duration (1 hour), "
        'reschedules it, and enqueues a BackgroundSyncService push',
        () async {
      final cancelled = <int>[];
      NotificationService.instance.debugOnCancel = cancelled.add;
      final scheduled = <Note>[];
      NotificationService.instance.debugOnSchedule = scheduled.add;
      var enqueued = 0;
      BackgroundSyncService.instance.debugEnqueue = () async {
        enqueued++;
      };
      final note = _note(
        id: 'snooze-default',
        reminderAt: DateTime.now().add(const Duration(minutes: 5)),
      );
      await DbService.instance.upsert(note);

      await handleBackgroundReminderAction(
        _actionResponse(payload: 'snooze-default', actionId: 'snooze'),
      );

      expect(cancelled, [note.notificationId]);
      expect(enqueued, 1);
      final stored = await DbService.instance.getById('snooze-default');
      final expected = DateTime.now().add(const Duration(hours: 1));
      expect(
        stored!.reminderAt!.difference(expected).inSeconds.abs(),
        lessThan(5),
      );
      expect(scheduled, hasLength(1));
      expect(scheduled.single.id, 'snooze-default');
      expect(stored.reminderResolved, isFalse);
      expect(stored.reminderHandledAt, isNotNull);
    });

    test('Snooze respects a configured custom delay', () async {
      await SnoozeSettings.instance.setMode(SnoozeMode.custom);
      await SnoozeSettings.instance.setCustomDelayMinutes(20);
      final scheduled = <Note>[];
      NotificationService.instance.debugOnSchedule = scheduled.add;
      final note = _note(
        id: 'snooze-custom',
        reminderAt: DateTime.now().add(const Duration(minutes: 5)),
      );
      await DbService.instance.upsert(note);

      await handleBackgroundReminderAction(
        _actionResponse(payload: 'snooze-custom', actionId: 'snooze'),
      );

      final stored = await DbService.instance.getById('snooze-custom');
      final expected = DateTime.now().add(const Duration(minutes: 20));
      expect(
        stored!.reminderAt!.difference(expected).inSeconds.abs(),
        lessThan(5),
      );
      expect(scheduled, hasLength(1));
    });

    test('Snooze respects a configured time-of-day', () async {
      await SnoozeSettings.instance.setMode(SnoozeMode.timeOfDay);
      await SnoozeSettings.instance.setTimeOfDayMinutes(9 * 60);
      final scheduled = <Note>[];
      NotificationService.instance.debugOnSchedule = scheduled.add;
      final note = _note(
        id: 'snooze-time-of-day',
        reminderAt: DateTime.now().add(const Duration(minutes: 5)),
      );
      await DbService.instance.upsert(note);

      await handleBackgroundReminderAction(
        _actionResponse(payload: 'snooze-time-of-day', actionId: 'snooze'),
      );

      final stored = await DbService.instance.getById('snooze-time-of-day');
      final now = DateTime.now();
      final today9am = DateTime(now.year, now.month, now.day, 9);
      final expected = today9am.isAfter(now)
          ? today9am
          : today9am.add(const Duration(days: 1));
      expect(stored!.reminderAt, expected);
      expect(scheduled, hasLength(1));
    });

    test('Snooze respects a configured "same time tomorrow", reading the '
        "note's own original reminderAt rather than any persisted clock "
        'time', () async {
      await SnoozeSettings.instance.setMode(
        SnoozeMode.sameTimeAsOriginalTomorrow,
      );
      final scheduled = <Note>[];
      NotificationService.instance.debugOnSchedule = scheduled.add;
      // Original reminder was for 8am - whatever time "now" actually is
      // when this test runs, 8am today has already passed by the time a
      // note can be snoozed, so this should resolve to 8am tomorrow.
      final now = DateTime.now();
      final originalReminderAt = DateTime(now.year, now.month, now.day, 8);
      final note = _note(
        id: 'snooze-same-time-tomorrow',
        reminderAt: originalReminderAt,
      );
      await DbService.instance.upsert(note);

      await handleBackgroundReminderAction(
        _actionResponse(
          payload: 'snooze-same-time-tomorrow',
          actionId: 'snooze',
        ),
      );

      final stored = await DbService.instance.getById(
        'snooze-same-time-tomorrow',
      );
      final expected = originalReminderAt.isAfter(now)
          ? originalReminderAt
          : originalReminderAt.add(const Duration(days: 1));
      expect(stored!.reminderAt, expected);
      expect(scheduled, hasLength(1));
    });

    test('a snooze action for a note that has since been deleted is a '
        'harmless no-op', () async {
      NotificationService.instance.debugOnSchedule = (_) {};

      await expectLater(
        handleBackgroundReminderAction(
          _actionResponse(payload: 'does-not-exist', actionId: 'snooze'),
        ),
        completes,
      );
    });

    test('a response with no payload is a harmless no-op', () async {
      await expectLater(
        handleBackgroundReminderAction(
          _actionResponse(payload: null, actionId: 'dismiss'),
        ),
        completes,
      );
    });

    test('a response with no actionId is a harmless no-op', () async {
      await expectLater(
        handleBackgroundReminderAction(
          _actionResponse(payload: 'some-note', actionId: null),
        ),
        completes,
      );
    });

    test('an unrecognized actionId is a harmless no-op, not treated as a '
        'snooze or dismiss', () async {
      final note = _note(
        id: 'unrecognized-action',
        reminderAt: DateTime.now().add(const Duration(hours: 1)),
      );
      await DbService.instance.upsert(note);

      await handleBackgroundReminderAction(
        _actionResponse(payload: 'unrecognized-action', actionId: 'nonsense'),
      );

      final stored = await DbService.instance.getById('unrecognized-action');
      expect(stored!.reminderResolved, isFalse);
      expect(
        stored.reminderAt!.millisecondsSinceEpoch,
        note.reminderAt!.millisecondsSinceEpoch,
      );
    });
  });
}

import 'package:flutter_test/flutter_test.dart';
import 'package:jotes/widgets/note_timestamps.dart';

void main() {
  final now = DateTime(2026, 12, 25, 15, 30);

  group('formatNoteTimestamp', () {
    test('today shows just the time', () {
      expect(
        formatNoteTimestamp(DateTime(2026, 12, 25, 9, 5), now: now),
        '9:05 AM',
      );
    });

    test('yesterday shows "Yesterday" and the time', () {
      expect(
        formatNoteTimestamp(DateTime(2026, 12, 24, 22, 0), now: now),
        'Yesterday, 10:00 PM',
      );
    });

    test('earlier this year shows the date without the year', () {
      expect(
        formatNoteTimestamp(DateTime(2026, 3, 7, 12, 0), now: now),
        'Mar 7',
      );
    });

    test('a previous year includes the year', () {
      expect(
        formatNoteTimestamp(DateTime(2025, 3, 7, 12, 0), now: now),
        'Mar 7, 2025',
      );
    });
  });

  group('noteTimestampsLabel', () {
    test('a note not edited since it was created shows only "Created" - '
        'its first autosave lands within a minute', () {
      final created = DateTime(2026, 12, 25, 9, 0);

      expect(
        noteTimestampsLabel(
          created,
          created.add(const Duration(seconds: 2)),
          now: now,
        ),
        'Created 9:00 AM',
      );
    });

    test('an edited note shows both', () {
      expect(
        noteTimestampsLabel(
          DateTime(2026, 3, 7, 12, 0),
          DateTime(2026, 12, 25, 9, 5),
          now: now,
        ),
        'Created Mar 7 · Edited 9:05 AM',
      );
    });
  });
}

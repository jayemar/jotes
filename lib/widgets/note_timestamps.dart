import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

/// Formats a note timestamp relative to [now], the way Keep's own
/// "Edited" footer does: a time for today, "Yesterday" plus a time,
/// otherwise a date (with the year only when it isn't this year).
String formatNoteTimestamp(DateTime t, {DateTime? now}) {
  final current = now ?? DateTime.now();
  final today = DateTime(current.year, current.month, current.day);
  final day = DateTime(t.year, t.month, t.day);
  if (day == today) return DateFormat('h:mm a').format(t);
  if (day == today.subtract(const Duration(days: 1))) {
    return 'Yesterday, ${DateFormat('h:mm a').format(t)}';
  }
  if (t.year == current.year) return DateFormat('MMM d').format(t);
  return DateFormat('MMM d, yyyy').format(t);
}

/// The text of [NoteTimestamps] - just "Created ..." while the note
/// hasn't been edited since (an editedAt within a minute of created is
/// the first autosave of a new note, not a later edit), otherwise
/// "Created ... · Edited ...".
String noteTimestampsLabel(
  DateTime created,
  DateTime editedAt, {
  DateTime? now,
}) {
  final createdText = 'Created ${formatNoteTimestamp(created, now: now)}';
  if (editedAt.difference(created) < const Duration(minutes: 1)) {
    return createdText;
  }
  return '$createdText · Edited ${formatNoteTimestamp(editedAt, now: now)}';
}

/// The small "Created ... · Edited ..." line at the bottom of the note
/// editor - see Note.created and Note.editedAt for what each records.
class NoteTimestamps extends StatelessWidget {
  final DateTime created;
  final DateTime editedAt;
  final Color color;

  const NoteTimestamps({
    super.key,
    required this.created,
    required this.editedAt,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Text(
        noteTimestampsLabel(created, editedAt),
        key: const Key('note_timestamps'),
        textAlign: TextAlign.end,
        style: TextStyle(fontSize: 12, color: color),
      ),
    );
  }
}

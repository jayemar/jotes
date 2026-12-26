import 'dart:async';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';
import '../models/board.dart';
import '../models/note.dart';
import '../models/repeat_rule.dart';
import '../providers/boards_provider.dart';
import '../providers/note_toolbar_provider.dart';
import '../providers/notes_provider.dart';
import '../services/markdown_export_service.dart';
import '../services/notification_appearance_settings.dart';
import '../services/notification_service.dart';
import '../services/share_intent_service.dart';
import '../widgets/color_picker_sheet.dart';
import '../widgets/note_body_editor.dart';
import '../widgets/note_link_picker.dart';
import '../widgets/note_timestamps.dart';
import 'boards_screen.dart';
import 'note_toolbar_settings_screen.dart';
import 'reminder_edit_screen.dart';

const _uuid = Uuid();

class NoteEditorScreen extends ConsumerStatefulWidget {
  final Note? existing;

  // Pre-fills a brand-new note (only meaningful together with existing:
  // null) - used when jotes is opened as a share target (see main.dart's
  // _openNoteFromShare/ShareIntentService): initialBody is the shared
  // text, initialTitle the shared subject, if the sending app provided
  // one.
  final String? initialTitle;
  final String? initialBody;

  /// Pre-files a brand-new note into a board (only meaningful together
  /// with existing: null, same as initialTitle/initialBody above) - set
  /// when opened via the "+" button while viewing a specific board's own
  /// notes (see NotesScreen._openNote), so the new note lands there
  /// instead of unsorted.
  final String? initialBoardId;

  const NoteEditorScreen({
    super.key,
    this.existing,
    this.initialTitle,
    this.initialBody,
    this.initialBoardId,
  });

  @override
  ConsumerState<NoteEditorScreen> createState() => _NoteEditorScreenState();
}

class _NoteEditorScreenState extends ConsumerState<NoteEditorScreen> {
  final _bodyEditorKey = GlobalKey<NoteBodyEditorState>();
  final _titleFocusNode = FocusNode();
  // canRequestFocus: false so clicking/tapping this button never steals
  // focus from the body editor's own TextField first - on desktop/web,
  // a focusable widget normally takes focus the instant it's clicked,
  // which fires NoteBodyEditorState._onEditFocusChanged synchronously
  // and flips it out of edit mode *before* the PopScope handler below
  // ever gets to check isEditingBody, making the "back out of edit mode
  // first" branch never trigger - back always closed the whole note on
  // the very first click while actively typing. Touch doesn't have this
  // problem (tapping a button on Android doesn't shift focus the same
  // way), which is why this only ever showed up on desktop/web.
  final _backButtonFocusNode = FocusNode(canRequestFocus: false);
  late TextEditingController _titleCtrl;
  late String _currentBody;
  late int _colorIndex;
  late String _noteId;
  DateTime? _reminderAt;
  bool _reminderResolved = false;
  RepeatRule? _repeatRule;
  int _repeatOccurrenceNumber = 1;
  String? _reminderSoundUri;
  String? _reminderSoundTitle;
  NotificationIconOption _reminderIcon = NotificationIconOption.defaultIcon;
  bool _pinned = false;
  String? _boardId;
  bool _dirty = false;
  bool _saving = false;

  // The most recent Note.updated this screen itself is responsible for -
  // either just saved locally or just applied from an incoming remote
  // update (see _maybeApplyRemoteUpdate). Distinguishes "this is our own
  // write echoing back through the realtime subscription" (updated is the
  // same instant, not after) from "a genuinely newer edit arrived from
  // another device" (updated is after) - without this, this screen would
  // reapply its own just-saved content to itself on every autosave.
  DateTime? _lastKnownUpdated;

  // The saved note's created/editedAt timestamps (null until this note is
  // first saved), and the title/body they were last saved with - see
  // _buildNote, which only stamps a fresh editedAt when the title or body
  // differs from these, so saving a color/pin/reminder change alone
  // doesn't read as an edit. Kept in sync with incoming remote updates by
  // _maybeApplyRemoteUpdate. Also what the "Created/Edited" footer shows.
  DateTime? _created;
  DateTime? _editedAt;
  String _savedTitle = '';
  String _savedBody = '';

  Timer? _autosaveTimer;
  static const _autosaveDebounce = Duration(seconds: 2);

  @override
  void initState() {
    super.initState();
    final n = widget.existing;
    _titleCtrl = TextEditingController(
      text: n?.title ?? widget.initialTitle ?? '',
    );
    _currentBody = n?.body ?? widget.initialBody ?? '';
    _colorIndex = n?.colorIndex ?? 0;
    _reminderAt = n?.reminderAt;
    _reminderResolved = n?.reminderResolved ?? false;
    _repeatRule = n?.repeatRule;
    _repeatOccurrenceNumber = n?.repeatOccurrenceNumber ?? 1;
    _pinned = n?.pinned ?? false;
    _boardId = n?.boardId ?? widget.initialBoardId;
    _lastKnownUpdated = n?.updated;
    _created = n?.created;
    _editedAt = n?.lastEdited;
    _savedTitle = n?.title ?? '';
    _savedBody = n?.body ?? '';
    // Generated once per editing session so repeated saves (e.g. multiple
    // back-button presses before the first save/pop completes) update the
    // same note instead of each minting a fresh id and creating a duplicate.
    _noteId = n?.id ?? _uuid.v4();

    if (n != null) {
      // Not part of Note itself (see NotificationAppearanceSettings' own
      // doc comment for why), so unlike every other field copied from `n`
      // above, this needs its own async load rather than being available
      // synchronously here.
      NotificationAppearanceSettings.instance.getForNote(n.id).then((
        appearance,
      ) {
        if (!mounted) return;
        setState(() {
          _reminderSoundUri = appearance.soundUri;
          _reminderSoundTitle = appearance.soundTitle;
          _reminderIcon = appearance.icon;
        });
      });
    }

    if (n == null &&
        widget.initialBody != null &&
        widget.initialBody!.isNotEmpty) {
      // A shared-in note counts as "content to save" the moment it lands,
      // unlike a genuinely blank new note - and, same reasoning as
      // _openReminderEditor/_clearReminder's own immediate saves, this
      // can't wait for PopScope's save-on-pop: leaving via the home button/app
      // switcher/OS process kill never triggers it, which would otherwise
      // silently discard a share the user never even got a chance to
      // reject.
      _dirty = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _save());
    }
  }

  @override
  void dispose() {
    _autosaveTimer?.cancel();
    _titleCtrl.dispose();
    _titleFocusNode.dispose();
    _backButtonFocusNode.dispose();
    super.dispose();
  }

  Note _buildNote() {
    final now = DateTime.now();
    final title = _titleCtrl.text.trim();
    // trimRight, not trim - a leading blank line is something the user
    // deliberately typed (e.g. to push the first real line down), so only
    // trailing whitespace (autosave/newline artifacts) gets stripped.
    final body = _currentBody.trimRight();
    final contentChanged = title != _savedTitle || body != _savedBody;
    return Note(
      id: _noteId,
      title: title,
      body: body,
      colorIndex: _colorIndex,
      reminderAt: _reminderAt,
      created: _created ?? now,
      updated: now,
      editedAt: contentChanged || _editedAt == null ? now : _editedAt,
      reminderResolved: _reminderResolved,
      repeatRule: _repeatRule,
      repeatOccurrenceNumber: _repeatOccurrenceNumber,
      pinned: _pinned,
      boardId: _boardId,
    );
  }

  Future<String?> _save() async {
    final note = _buildNote();
    if (note.isEmpty && widget.existing == null) return null;
    final error = await ref.read(notesProvider.notifier).addOrUpdate(note);
    if (mounted) {
      setState(() {
        _dirty = false;
        _lastKnownUpdated = note.updated;
        _created = note.created;
        _editedAt = note.editedAt;
        _savedTitle = note.title;
        _savedBody = note.body;
      });
    }
    return error;
  }

  /// Marks unsaved changes and (re)starts the autosave countdown - called
  /// on every keystroke/edit rather than saving immediately on each one, so
  /// typing doesn't hammer the notifier/network with a write per
  /// character. Previously this note only ever saved when the screen was
  /// popped, so a note left open and edited for a while never reached the
  /// server at all until closed - meaning a second device with the same
  /// note open had nothing to "follow along" with. This is what makes
  /// periodic saves happen while the note stays open.
  void _markDirty() {
    _dirty = true;
    _autosaveTimer?.cancel();
    _autosaveTimer = Timer(_autosaveDebounce, () {
      if (!mounted || !_dirty || _saving) return;
      _save();
    });
  }

  /// Applies an update to this same note that arrived from another device
  /// (via the realtime sync subscription -> notesProvider, watched below in
  /// build()) while this screen has it open. Only takes effect if this
  /// device has nothing of its own at risk of being overwritten: no
  /// unsaved local edits, and neither text field is actively focused (even
  /// unchanged-but-focused is excluded, since resetting a focused
  /// TextField's controller out from under a live cursor is jarring
  /// regardless of whether anything was actually typed yet). This is what
  /// lets a device just viewing a note "follow along" as another device
  /// edits it, without a real operational-transform/merge system - still
  /// simple last-write-wins, consistent with SyncNotifier.mergeSync.
  void _maybeApplyRemoteUpdate(Note remote) {
    final lastKnown = _lastKnownUpdated;
    if (lastKnown != null && !remote.updated.isAfter(lastKnown)) {
      return; // our own write echoing back, or already-applied/stale
    }
    if (_dirty) return;
    if (_titleFocusNode.hasFocus) return;
    if (_bodyEditorKey.currentState?.isEditingBody == true) return;

    setState(() {
      _titleCtrl.text = remote.title;
      _currentBody = remote.body;
      _colorIndex = remote.colorIndex;
      _reminderAt = remote.reminderAt;
      _reminderResolved = remote.reminderResolved;
      _repeatRule = remote.repeatRule;
      _repeatOccurrenceNumber = remote.repeatOccurrenceNumber;
      _pinned = remote.pinned;
      _lastKnownUpdated = remote.updated;
      _created = remote.created;
      _editedAt = remote.lastEdited;
      _savedTitle = remote.title;
      _savedBody = remote.body;
    });
    _bodyEditorKey.currentState?.applyExternalBody(remote.body);
  }

  /// Opens ReminderEditScreen (date/time/repeat all together, modeled on
  /// Google Calendar's own event screen - see its own doc comment) whether
  /// this note already has a reminder or not; that screen itself covers
  /// both setting/editing and removing one, so there's no separate "which
  /// mode" branch here the way the old picker chain needed.
  Future<void> _openReminderEditor() async {
    final result = await Navigator.push<ReminderEditResult>(
      context,
      MaterialPageRoute(
        builder: (_) => ReminderEditScreen(
          initialReminderAt: _reminderAt,
          initialRepeatRule: _repeatRule,
          initialSoundUri: _reminderSoundUri,
          initialSoundTitle: _reminderSoundTitle,
          initialIcon: _reminderIcon,
        ),
      ),
    );
    if (result == null || !mounted) return;

    switch (result) {
      case ReminderSet(
        :final reminderAt,
        :final repeatRule,
        :final soundUri,
        :final soundTitle,
        :final icon,
      ):
        setState(() {
          _reminderAt = reminderAt;
          // A fresh reminder cycle - see Note.reminderResolved's own doc
          // comment for why whoever sets a new reminderAt is responsible
          // for also clearing this, rather than something downstream
          // inferring it. Same reasoning for starting back at occurrence
          // 1 - the user just explicitly (re)configured this reminder
          // from scratch, so whatever occurrence count an old rule had
          // reached is no longer meaningful.
          _reminderResolved = false;
          _repeatRule = repeatRule;
          _repeatOccurrenceNumber = 1;
          _reminderSoundUri = soundUri;
          _reminderSoundTitle = soundTitle;
          _reminderIcon = icon;
          _dirty = true;
        });
        // Persisted separately from the note itself - see
        // NotificationAppearanceSettings' own doc comment for why this
        // isn't just another Note field.
        await NotificationAppearanceSettings.instance.setForNote(
          _noteId,
          NoteNotificationAppearance(
            soundUri: soundUri,
            soundTitle: soundTitle,
            icon: icon,
          ),
        );
        // Persist (and thus actually schedule the notification) right
        // now, rather than deferring to the pop-triggered autosave:
        // leaving the screen via the home button/app switcher/OS process
        // kill never triggers PopScope, so a reminder set here would
        // otherwise silently never be saved or scheduled at all.
        final scheduleError = await _save();
        if (!mounted) return;
        await _showReminderSchedulingWarnings(scheduleError);
        // Confirming a reminder (the checkmark on ReminderEditScreen) is
        // treated as "done with this note for now" - back out to the
        // notes list immediately rather than leaving the user back on
        // the note they were just configuring a reminder for. Goes
        // through the normal pop path (PopScope above), not a bare
        // Navigator.pop, so it still behaves exactly like tapping the
        // back arrow would - here that's a no-op re-save, since the
        // explicit _save() above already cleared _dirty.
        if (mounted) Navigator.pop(context);
      case ReminderRemoved():
        await _clearReminder();
    }
  }

  /// Surfaces only genuine problems after a reminder is saved - the real
  /// error from the scheduling attempt itself if there was one (this is
  /// the actual outcome, not a guess - a permission check alone could
  /// claim success while the real zonedSchedule() call silently failed for
  /// an unrelated reason), else whichever permission problem would stop it
  /// from firing even though scheduling itself didn't throw. Deliberately
  /// has no "success" case of its own - ReminderEditScreen already showed
  /// exactly what was being saved before the checkmark was tapped, so a
  /// further "Reminder set" confirmation here would just be redundant
  /// friction on top of that, unlike the old picker-chain flow that had no
  /// other point where the chosen time was ever shown back for review.
  Future<void> _showReminderSchedulingWarnings(String? scheduleError) async {
    if (scheduleError != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Reminder could not be scheduled: $scheduleError'),
          duration: const Duration(seconds: 10),
        ),
      );
      return;
    }

    // Notifications-disabled is checked first and takes priority: it's the
    // more fundamental blocker (nothing can show at all, regardless of
    // exact-alarm scheduling), and Android will silently drop a scheduled
    // notification with no error if this is off, so it needs its own
    // explicit check rather than assuming exact-alarm status covers it.
    final notifsEnabled = await NotificationService.instance
        .notificationsEnabled();
    if (!mounted) return;
    if (!notifsEnabled) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text(
            "Reminders won't fire - notifications are disabled for jotes.",
          ),
          action: SnackBarAction(
            label: 'Fix',
            onPressed: () =>
                NotificationService.instance.requestNotificationsAccess(),
          ),
          duration: const Duration(seconds: 6),
        ),
      );
      return;
    }

    final exactAlarmsPermitted = await NotificationService.instance
        .exactAlarmsPermitted();
    if (!mounted) return;
    if (!exactAlarmsPermitted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text(
            "Reminders may not fire - this device hasn't granted exact "
            'alarm access.',
          ),
          action: SnackBarAction(
            label: 'Fix',
            onPressed: () =>
                NotificationService.instance.requestExactAlarmsAccess(),
          ),
          duration: const Duration(seconds: 6),
        ),
      );
    }
  }

  /// Clears the reminder and saves immediately - same reasoning as
  /// _openReminderEditor's own immediate save: leaving the screen via the
  /// home button/app switcher/OS process kill never triggers PopScope, so a
  /// removed reminder would otherwise silently keep firing (its tray
  /// notification never actually cancelled - see NotesNotifier.addOrUpdate,
  /// which cancels the old alarm on every save) until the note happened to
  /// be saved some other way.
  Future<void> _clearReminder() async {
    setState(() {
      _reminderAt = null;
      _reminderResolved = false;
      // Meaningless with no reminderAt to advance - see Note.repeatRule's
      // own doc comment.
      _repeatRule = null;
      _repeatOccurrenceNumber = 1;
      _reminderSoundUri = null;
      _reminderSoundTitle = null;
      _reminderIcon = NotificationIconOption.defaultIcon;
      _dirty = true;
    });
    await NotificationAppearanceSettings.instance.clearForNote(_noteId);
    await _save();
  }

  Future<void> _pickColor(BuildContext anchorContext) async {
    final index = await showColorPickerSheet(
      anchorContext,
      selected: _colorIndex,
    );
    if (index == null || !mounted) return;
    setState(() => _colorIndex = index);
    _markDirty();
  }

  /// Saves immediately rather than deferring to the usual debounced
  /// autosave (see _markDirty) - same reasoning as _clearReminder's own
  /// immediate save: pinning's whole point is to change this note's
  /// position in the grid/list, and leaving this screen via the home
  /// button/app switcher before the debounce fires would otherwise show
  /// the pin having silently done nothing.
  Future<void> _togglePinned() async {
    setState(() {
      _pinned = !_pinned;
      _dirty = true;
    });
    await _save();
  }

  /// Value _pickBoard's popup resolves to for its "+ New board" entry -
  /// distinct from any real board id (those are UUIDs, see _uuid above)
  /// and from "" (already meaning "No board" - see _boardId's own clearing
  /// convention).
  static const _newBoardChoice = '__new_board__';

  /// Anchored right next to whichever widget triggered it (see
  /// color_picker_sheet.dart's own doc comment for the same technique),
  /// listing every board (plus "No board" to clear the current one, and
  /// "+ New board" to create and immediately file into one without
  /// leaving this screen) and assigning the choice immediately - same
  /// "saves right away" reasoning as [_togglePinned]'s own doc comment,
  /// since this also changes where the note shows up (out of whichever
  /// board's own filtered view it used to be in).
  Future<void> _pickBoard(BuildContext anchorContext) async {
    final boards = await ref.read(boardsProvider.future);
    if (!mounted || !anchorContext.mounted) return;

    final overlay =
        Overlay.of(anchorContext).context.findRenderObject() as RenderBox;
    final button = anchorContext.findRenderObject() as RenderBox;
    final position = RelativeRect.fromRect(
      Rect.fromPoints(
        button.localToGlobal(Offset.zero, ancestor: overlay),
        button.localToGlobal(
          button.size.bottomRight(Offset.zero),
          ancestor: overlay,
        ),
      ),
      Offset.zero & overlay.size,
    );

    final choice = await showMenu<String>(
      context: anchorContext,
      position: position,
      items: [
        const PopupMenuItem(
          key: Key('move_to_board_new'),
          value: _newBoardChoice,
          child: ListTile(
            leading: Icon(Icons.add),
            title: Text('New board'),
            contentPadding: EdgeInsets.zero,
          ),
        ),
        const PopupMenuDivider(),
        if (boards.isEmpty)
          const PopupMenuItem(
            enabled: false,
            child: Text(
              'No boards yet',
              style: TextStyle(fontStyle: FontStyle.italic),
            ),
          ),
        PopupMenuItem(
          key: const Key('move_to_board_none'),
          value: '',
          child: ListTile(
            leading: const Icon(Icons.close),
            title: const Text('No board'),
            trailing: _boardId == null ? const Icon(Icons.check) : null,
            contentPadding: EdgeInsets.zero,
          ),
        ),
        for (final board in boards)
          PopupMenuItem(
            key: Key('move_to_board_${board.id}'),
            value: board.id,
            child: ListTile(
              leading: const Icon(Icons.dashboard_outlined),
              title: Text(board.name),
              trailing: _boardId == board.id
                  ? const Icon(Icons.check)
                  : null,
              contentPadding: EdgeInsets.zero,
            ),
          ),
      ],
    );
    if (choice == null || !mounted || !anchorContext.mounted) return;

    final boardId = choice == _newBoardChoice
        ? await _createAndPickBoard(anchorContext)
        : choice;
    if (boardId == null || !mounted) return;

    setState(() {
      _boardId = boardId.isEmpty ? null : boardId;
      _dirty = true;
    });
    await _save();
  }

  /// Prompts for a name (same dialog BoardsScreen itself uses) and creates
  /// the board, returning its new id to file this note into - or null if
  /// the dialog was cancelled/left blank, in which case _pickBoard leaves
  /// the note's board untouched rather than clearing it.
  Future<String?> _createAndPickBoard(BuildContext context) async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => const BoardNameDialog(title: 'New board'),
    );
    if (name == null || name.trim().isEmpty || !mounted) return null;

    final now = DateTime.now();
    final board = Board(
      id: _uuid.v4(),
      name: name.trim(),
      created: now,
      updated: now,
    );
    await ref.read(boardsProvider.notifier).addOrUpdate(board);
    return board.id;
  }

  /// Opens the global (not per-note) toolbar order/visibility preferences
  /// - see NoteToolbarSettingsScreen. Nothing to apply on return: the
  /// bottom toolbar below already rebuilds on its own from
  /// noteToolbarProvider, the same live-updating a Riverpod watch always
  /// gives for free.
  Future<void> _openToolbarSettings() async {
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const NoteToolbarSettingsScreen()),
    );
  }

  /// Exports the note's current in-progress state (not just its last-saved
  /// version), so exporting works even before the note has ever been
  /// saved.
  Future<void> _exportToMarkdown() async {
    final note = _buildNote();
    await FilePicker.platform.saveFile(
      fileName: '${MarkdownExportService.instance.suggestedFilename(note)}.md',
      type: FileType.custom,
      allowedExtensions: ['md'],
      bytes: utf8.encode(MarkdownExportService.instance.toMarkdown(note)),
    );
  }

  /// Shares the note's current in-progress state via the OS share sheet,
  /// same content/format as [_exportToMarkdown] (reusing
  /// MarkdownExportService.toMarkdown - one place decides how a note
  /// renders as text, whether it leaves the app as a .md file or a share
  /// intent) rather than opening a file picker. Goes through
  /// ShareIntentService's own native implementation rather than the
  /// share_plus package - see its shareText doc comment for why.
  Future<void> _shareNote() async {
    final note = _buildNote();
    final text = MarkdownExportService.instance.toMarkdown(note);
    if (text.trim().isEmpty) return;
    await ShareIntentService.instance.shareText(
      text: text,
      subject: note.title.isEmpty ? null : note.title,
    );
  }

  /// Duplicate/Delete both need a real persisted note to act on -
  /// widget.existing for a note this screen was opened on, or (now that
  /// both are offered right away, not just once widget.existing != null)
  /// an immediate save for a brand-new note that hasn't hit the ~2-second
  /// autosave debounce yet (see _markDirty) or been saved any other way.
  /// Returns null, meaning "nothing to act on", only for a genuinely empty
  /// new note - same guard _save() itself already applies, so this never
  /// persists a blank note just because the menu was opened.
  Future<Note?> _ensurePersisted() async {
    final existing = widget.existing;
    if (existing != null) return existing;
    await _save();
    final note = _buildNote();
    return note.isEmpty ? null : note;
  }

  /// Duplicates this note into a brand-new one with a fresh id, saved
  /// immediately once a title is confirmed - "Make a copy", matching Keep.
  /// Asks for the new note's title first (pre-filled with this note's own
  /// title) rather than silently reusing it verbatim, since two notes with
  /// an identical title sitting side by side in the grid would otherwise be
  /// hard to tell apart at a glance. Stays on this (the original) note
  /// rather than navigating to the duplicate, since jumping to a different
  /// note out from under whatever the user was just looking at would be
  /// more disorienting than useful. The reminder is deliberately not
  /// carried over - two notes silently sharing the same alert time would be
  /// confusing, and the user almost certainly wants to set a fresh one (or
  /// none) for the duplicate explicitly rather than have it inherited
  /// silently.
  Future<void> _duplicateNote() async {
    final source = await _ensurePersisted();
    if (source == null || !mounted) return;

    final newTitle = await showDialog<String>(
      context: context,
      builder: (dialogContext) =>
          _DuplicateTitleDialog(initialTitle: source.title),
    );
    if (newTitle == null || !mounted) return;

    final now = DateTime.now();
    final duplicate = Note(
      id: _uuid.v4(),
      title: newTitle.trim(),
      body: source.body,
      colorIndex: source.colorIndex,
      created: now,
      updated: now,
      editedAt: now,
    );
    await ref.read(notesProvider.notifier).addOrUpdate(duplicate);
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('Note duplicated')));
  }

  /// Deletes this note after an explicit confirmation - unlike the bulk
  /// delete from the note grid's selection mode (see
  /// NotesScreen._deleteSelected, which doesn't confirm), reaching this is
  /// only a single tap away during normal browsing here, with no separate
  /// "enter selection mode" gesture already signaling deliberate intent -
  /// see DbService.delete, this is a real local delete, not a recoverable
  /// soft one.
  Future<void> _deleteNote() async {
    final source = await _ensurePersisted();
    if (!mounted) return;
    if (source == null) {
      // Never persisted and still empty - nothing to delete, so this is
      // just closing the screen, same as backing out of a blank new note
      // normally does (see PopScope below).
      Navigator.of(context).pop();
      return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete note?'),
        content: const Text('This cannot be undone.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    _autosaveTimer?.cancel();
    // Blocks PopScope's own save-on-pop from resurrecting this note if it
    // gets invoked again as part of the pop triggered below - same
    // reasoning as the real back-button path further down, which sets
    // this before its own nav.pop() for the same reason.
    _saving = true;
    await ref.read(notesProvider.notifier).delete(source);
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final bgColor = noteColorFor(context, _colorIndex);
    final isDark =
        ThemeData.estimateBrightnessForColor(bgColor) == Brightness.dark;
    final textColor = isDark ? Colors.white : Colors.black87;
    final hintColor = textColor.withAlpha(100);
    // A fixed link-blue (lighter on a dark note, darker on a light one, same
    // idea as textColor/hintColor above) rather than deriving it from the
    // note's own background color - links are conventionally blue
    // regardless of surrounding color, and this app's note backgrounds span
    // ten different hues (see kNoteColors/kNoteColorsDark in note.dart) that
    // a single derived tint couldn't reliably stay legible against.
    final linkColor = isDark ? Colors.lightBlueAccent : Colors.blue;
    // Drives the bottom toolbar's own order/visibility - see
    // NoteToolbarSettingsScreen. Watched (not read) so toggling a tool
    // there is reflected here the moment this screen is next visible,
    // without needing to pop back through it explicitly.
    final toolbarState = ref.watch(noteToolbarProvider);
    // The toolbar only makes sense while there's a software keyboard to
    // type into - on mobile it's shown exactly when one is, so it isn't
    // sitting there uselessly (and eating screen space) whenever the note
    // is just being viewed/scrolled rather than actively edited. There's no
    // reliable on-screen-keyboard signal on the web (a desktop browser's
    // viewInsets.bottom never reflects one), so it stays always-shown there,
    // same as before this became conditional.
    final keyboardVisible = MediaQuery.of(context).viewInsets.bottom > 0;
    final showToolbar = kIsWeb || keyboardVisible;

    // Live "follow along on another device" - see _maybeApplyRemoteUpdate.
    // Watched here (not just from NotesScreen) so an update to this note
    // specifically is picked up while it's open, not only once the list
    // screen underneath happens to rebuild.
    ref.listen<AsyncValue<List<Note>>>(notesProvider, (previous, next) {
      final notes = next.value;
      if (notes == null) return;
      for (final note in notes) {
        if (note.id == _noteId) {
          _maybeApplyRemoteUpdate(note);
          break;
        }
      }
    });

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop || _saving) return;
        // A pop attempt while the body editor is mid-edit (its raw-text
        // TextField is showing, not the normal view) should back out of
        // that first, not save-and-leave the whole note screen - without
        // this there'd be no way to "cancel out of" edit mode via the
        // back button short of tapping elsewhere first.
        if (_bodyEditorKey.currentState?.isEditingBody == true) {
          _bodyEditorKey.currentState?.exitEditMode();
          return;
        }
        _autosaveTimer?.cancel();
        _saving = true;
        final nav = Navigator.of(context);
        try {
          // _dirty alone, not "or this is an existing note" - every real
          // mutation path already sets it (title/body via _markDirty,
          // color, reminder set/clear, pin), so unconditionally saving an
          // existing note here regardless of _dirty was a no-op-content
          // save that still stamped a fresh `updated` - which "sort by
          // last edited" (see NoteSortOrder.updatedNewest/updatedOldest)
          // then read as a real edit, reordering a note just from opening
          // and closing it with nothing changed.
          if (_dirty) await _save();
        } finally {
          _saving = false;
        }
        if (mounted) nav.pop();
      },
      child: Scaffold(
        backgroundColor: bgColor,
        appBar: AppBar(
          backgroundColor: bgColor,
          elevation: 0,
          foregroundColor: textColor,
          // Replaces the AppBar's own auto-inserted BackButton - see
          // _backButtonFocusNode's own doc comment for why a plain
          // focusable one races with exiting edit mode.
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            tooltip: 'Back',
            focusNode: _backButtonFocusNode,
            onPressed: () => Navigator.maybePop(context),
          ),
          actions: [
            _ReminderPillButton(
              reminderAt: _reminderAt,
              iconColor: textColor,
              onPressed: _openReminderEditor,
            ),
            const SizedBox(width: 4),
            // Far right, after the reminder pill - was in the bottom
            // toolbar, but that row is for text-editing tools specifically
            // (see NoteToolbarTool), not whole-note actions like this menu.
            Builder(
              builder: (menuButtonContext) => PopupMenuButton<String>(
                key: const Key('note_more_menu'),
                icon: Icon(Icons.more_vert, color: textColor),
                tooltip: 'More options',
                onSelected: (value) {
                  switch (value) {
                    case 'pin':
                      _togglePinned();
                    case 'board':
                      _pickBoard(menuButtonContext);
                    case 'color':
                      _pickColor(menuButtonContext);
                    case 'export':
                      _exportToMarkdown();
                    case 'share':
                      _shareNote();
                    case 'duplicate':
                      _duplicateNote();
                    case 'toolbar':
                      _openToolbarSettings();
                    case 'delete':
                      _deleteNote();
                  }
                },
                itemBuilder: (context) => [
                  PopupMenuItem(
                    value: 'pin',
                    child: ListTile(
                      leading: Icon(
                        _pinned ? Icons.push_pin : Icons.push_pin_outlined,
                      ),
                      title: Text(_pinned ? 'Unpin' : 'Pin'),
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'board',
                    child: ListTile(
                      leading: Icon(Icons.dashboard_outlined),
                      title: Text('Move to board'),
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'color',
                    child: ListTile(
                      leading: Icon(Icons.palette_outlined),
                      title: Text('Change color'),
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'export',
                    child: ListTile(
                      leading: Icon(Icons.ios_share_outlined),
                      title: Text('Export as Markdown'),
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'share',
                    child: ListTile(
                      leading: Icon(Icons.share_outlined),
                      title: Text('Share'),
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                  // Offered right away, even for a brand-new note that
                  // hasn't autosaved yet - _duplicateNote/_deleteNote
                  // persist it immediately via _ensurePersisted rather
                  // than requiring widget.existing != null first.
                  const PopupMenuItem(
                    value: 'duplicate',
                    child: ListTile(
                      leading: Icon(Icons.copy_outlined),
                      title: Text('Duplicate'),
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'toolbar',
                    child: ListTile(
                      leading: Icon(Icons.build_outlined),
                      title: Text('Customize toolbar'),
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                  const PopupMenuDivider(),
                  const PopupMenuItem(
                    value: 'delete',
                    child: ListTile(
                      leading: Icon(Icons.delete_outline),
                      title: Text('Delete'),
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        body: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                key: const Key('title_field'),
                controller: _titleCtrl,
                focusNode: _titleFocusNode,
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w600,
                  color: textColor,
                ),
                decoration: InputDecoration(
                  hintText: 'Title',
                  hintStyle: TextStyle(color: hintColor),
                  border: InputBorder.none,
                ),
                textInputAction: TextInputAction.next,
                onChanged: (_) => _markDirty(),
                onSubmitted: (_) => _bodyEditorKey.currentState?.focusBody(),
                textCapitalization: TextCapitalization.sentences,
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: NoteBodyEditor(
                  key: _bodyEditorKey,
                  initialBody:
                      widget.existing?.body ?? widget.initialBody ?? '',
                  noteId: _noteId,
                  textColor: textColor,
                  hintColor: hintColor,
                  linkColor: linkColor,
                  autofocusFirst: widget.existing == null,
                  onChanged: (body) {
                    _currentBody = body;
                    _markDirty();
                    // Every structural checklist change (the only kind
                    // that pushes an undo step - see NoteBodyEditorState)
                    // also fires this, so it doubles as the trigger to
                    // re-check canUndo for the toolbar button below.
                    setState(() {});
                  },
                  // Keeps the move-up/move-down buttons' enabled state (see
                  // isEditingBody below) in sync with every view/edit mode
                  // transition, not just the next unrelated rebuild -
                  // separate from onChanged above since switching modes
                  // alone shouldn't mark the note dirty or restart autosave.
                  onModeChanged: () => setState(() {}),
                ),
              ),
            ),
            // Hidden while typing on mobile, same as Keep - the toolbar
            // takes this spot then. Only once the note has been saved, so
            // a brand-new blank note doesn't claim to have been created.
            if (!keyboardVisible && _created != null && _editedAt != null)
              SafeArea(
                top: false,
                // The toolbar below handles the bottom inset when shown.
                bottom: !showToolbar,
                child: NoteTimestamps(
                  created: _created!,
                  editedAt: _editedAt!,
                  color: hintColor,
                ),
              ),
            if (showToolbar)
              SafeArea(
                top: false,
                // On a device with an on-screen nav bar, this row otherwise
                // sits flush against it with no margin, the same class of
                // problem seen in the drawer's pinned bottom section.
                minimum: const EdgeInsets.only(bottom: 8),
                child: Container(
                  key: const Key('note_toolbar_container'),
                  // Without this, the Container shrinks to whatever width
                  // the scrollable Row's own content needs (e.g. just a
                  // couple of tools, if most are hidden), so the separator
                  // border below would stop short of the screen's edge
                  // instead of spanning it - same reasoning SizedBox.expand
                  // gets elsewhere in this app for a GestureDetector's hit
                  // area (see note_body_view.dart), just for width here.
                  width: double.infinity,
                  decoration: BoxDecoration(
                    color: bgColor,
                    border: const Border(
                      top: BorderSide(color: Colors.black12),
                    ),
                  ),
                  // Horizontally scrollable - the tool count is user-
                  // configurable (see NoteToolbarSettingsScreen), so this
                  // must not assume they always fit a narrow screen.
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (final tool in toolbarState.visibleInOrder)
                          _toolButton(tool, textColor),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// Builds one bottom-toolbar icon button for [tool] - which
  /// NoteBodyEditorState method it calls and whether it's currently
  /// enabled both follow directly from [tool] itself; only bold/italic/
  /// strikethrough/code/moveUp/moveDown/indent/outdent/cutLine/paste/undo/
  /// insertNoteLink can be disabled (each needs an active cursor, or - for
  /// undo - something to actually undo), matching exactly how these tools
  /// already behaved before becoming user-reorderable/hideable (see
  /// NoteToolbarTool).
  Widget _toolButton(NoteToolbarTool tool, Color textColor) {
    final isEditing = _bodyEditorKey.currentState?.isEditingBody == true;
    final VoidCallback? onPressed = switch (tool) {
      NoteToolbarTool.checklist =>
        () => _bodyEditorKey.currentState?.toggleChecklistLine(),
      NoteToolbarTool.bullet =>
        () => _bodyEditorKey.currentState?.toggleBulletLine(),
      NoteToolbarTool.heading =>
        () => _bodyEditorKey.currentState?.toggleHeadingLine(),
      NoteToolbarTool.bold =>
        isEditing ? () => _bodyEditorKey.currentState?.toggleBold() : null,
      NoteToolbarTool.italic =>
        isEditing ? () => _bodyEditorKey.currentState?.toggleItalic() : null,
      NoteToolbarTool.strikethrough =>
        isEditing
            ? () => _bodyEditorKey.currentState?.toggleStrikethrough()
            : null,
      NoteToolbarTool.code =>
        isEditing ? () => _bodyEditorKey.currentState?.toggleCode() : null,
      NoteToolbarTool.moveUp =>
        isEditing ? () => _bodyEditorKey.currentState?.moveLineUp() : null,
      NoteToolbarTool.moveDown =>
        isEditing ? () => _bodyEditorKey.currentState?.moveLineDown() : null,
      NoteToolbarTool.indent =>
        isEditing ? () => _bodyEditorKey.currentState?.indentCurrentLine() : null,
      NoteToolbarTool.outdent =>
        isEditing
            ? () => _bodyEditorKey.currentState?.outdentCurrentLine()
            : null,
      NoteToolbarTool.cutLine =>
        isEditing ? () => _bodyEditorKey.currentState?.cutLine() : null,
      NoteToolbarTool.paste =>
        isEditing ? () => _bodyEditorKey.currentState?.pasteAtCursor() : null,
      NoteToolbarTool.undo =>
        _bodyEditorKey.currentState?.canUndo == true
            ? () => _bodyEditorKey.currentState?.undo()
            : null,
      NoteToolbarTool.insertNoteLink =>
        isEditing ? () => _insertNoteLink() : null,
    };
    return IconButton(
      key: Key('note_toolbar_${tool.name}'),
      icon: noteToolbarIcon(tool, color: textColor),
      onPressed: onPressed,
      tooltip: tool.label,
    );
  }

  /// Opens the note-link picker and inserts a markdown link to whatever's
  /// picked at the body editor's current cursor - the toolbar's own
  /// entry point into the same picker the inline `[[` trigger uses (see
  /// note_body_editor.dart's detectNoteLinkTrigger/insertNoteLink).
  Future<void> _insertNoteLink() async {
    final note = await pickNoteToLink(context, excludeNoteId: _noteId);
    if (note == null || !mounted) return;
    _bodyEditorKey.currentState?.insertNoteLink(note);
  }
}

/// Always-present rounded-square icon button in the editor's top app bar,
/// matching Keep's pin/reminder/archive pill convention - jotes only has
/// a reminder toggle, so this is the sole pill rather than one of several.
class _ReminderPillButton extends StatelessWidget {
  final DateTime? reminderAt;
  final Color iconColor;
  final VoidCallback onPressed;

  const _ReminderPillButton({
    required this.reminderAt,
    required this.iconColor,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final reminderAt = this.reminderAt;
    final IconData icon;
    final String tooltip;
    if (reminderAt == null) {
      icon = Icons.add_alert_outlined;
      tooltip = 'Set reminder';
    } else if (reminderAt.isAfter(DateTime.now())) {
      icon = Icons.alarm;
      tooltip = 'Reminder options';
    } else {
      icon = Icons.alarm_off;
      tooltip = 'Reminder options';
    }

    return Material(
      color: iconColor.withAlpha(25),
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onPressed,
        child: Tooltip(
          message: tooltip,
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: Icon(icon, color: iconColor, size: 20),
          ),
        ),
      ),
    );
  }
}

/// Title prompt shown by _duplicateNote. A dedicated StatefulWidget rather
/// than a bare TextEditingController built inline in _duplicateNote - the
/// latter was tried first and disposed the controller itself right after
/// showDialog returned, which crashed ("used after being disposed")
/// because the dialog route's closing animation was still rebuilding this
/// field for a few more frames after that. Owning the controller here ties
/// its lifecycle to this widget's own dispose(), which the framework only
/// calls once the route is actually gone.
class _DuplicateTitleDialog extends StatefulWidget {
  final String initialTitle;

  const _DuplicateTitleDialog({required this.initialTitle});

  @override
  State<_DuplicateTitleDialog> createState() => _DuplicateTitleDialogState();
}

class _DuplicateTitleDialogState extends State<_DuplicateTitleDialog> {
  late final _titleCtrl = TextEditingController(text: widget.initialTitle);

  @override
  void dispose() {
    _titleCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Duplicate note'),
      content: TextField(
        key: const Key('duplicate_note_title_field'),
        controller: _titleCtrl,
        autofocus: true,
        decoration: const InputDecoration(labelText: 'Title'),
        textCapitalization: TextCapitalization.sentences,
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _titleCtrl.text),
          child: const Text('Duplicate'),
        ),
      ],
    );
  }
}

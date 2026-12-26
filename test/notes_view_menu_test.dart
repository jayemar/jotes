import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jotes/models/note.dart';
import 'package:jotes/providers/notes_provider.dart';
import 'package:jotes/screens/notes_screen.dart';
import 'package:jotes/widgets/note_card.dart';
import 'package:shared_preferences/shared_preferences.dart';

Note _note(
  String id, {
  String title = '',
  DateTime? reminderAt,
  DateTime? updated,
}) {
  final now = DateTime.now();
  return Note(
    id: id,
    title: title,
    reminderAt: reminderAt,
    created: now,
    updated: updated ?? now,
  );
}

class _FakeNotesNotifier extends NotesNotifier {
  _FakeNotesNotifier(this._initial);
  final List<Note> _initial;

  @override
  Future<List<Note>> build() async => _initial;

  /// Lets a test simulate a reorder (e.g. an edit bumping a note to the
  /// top under "last edited, newest first") without going through a real
  /// addOrUpdate round-trip - see the card-grid reflow group below.
  void setNotes(List<Note> notes) => state = AsyncData(notes);
}

Future<_FakeNotesNotifier> _pumpNotes(
  WidgetTester tester,
  List<Note> notes, {
  Map<String, Object> initialPrefs = const {},
  // Simulates a device's bottom safe-area inset (e.g. an on-screen
  // gesture/nav bar) - see the "bottom safe-area padding" group below.
  double bottomInset = 0,
}) async {
  SharedPreferences.setMockInitialValues(initialPrefs);
  final notifier = _FakeNotesNotifier(notes);
  final container = ProviderContainer(
    overrides: [notesProvider.overrideWith(() => notifier)],
  );
  addTearDown(container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(padding: EdgeInsets.only(bottom: bottomInset)),
          child: const NotesScreen(),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return notifier;
}

Future<void> _openMenu(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('notes_view_menu')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'the overflow menu sits to the right of the sync indicator and shows '
    'the current filter/layout/sort choices',
    (tester) async {
      await _pumpNotes(tester, [_note('a', title: 'Only note')]);

      expect(
        tester.getCenter(find.byKey(const Key('notes_view_menu'))).dx,
        greaterThan(
          tester.getCenter(find.byKey(const Key('sync_indicator_button'))).dx,
        ),
      );

      await _openMenu(tester);

      expect(find.text('Filter'), findsOneWidget);
      expect(find.text('All notes'), findsOneWidget);
      expect(find.text('Layout'), findsOneWidget);
      expect(find.text('Card'), findsOneWidget);
      expect(find.text('Sort by'), findsOneWidget);
      expect(find.text('Last edited (newest first)'), findsOneWidget);
    },
  );

  group('Filter', () {
    testWidgets(
      'choosing "With reminders" narrows the grid and updates the '
      'subtitle shown back in the menu',
      (tester) async {
        await _pumpNotes(
          tester,
          [
            _note('no-reminder', title: 'No reminder'),
            _note(
              'has-reminder',
              title: 'Has reminder',
              reminderAt: DateTime.now().add(const Duration(hours: 1)),
            ),
          ],
          initialPrefs: {'notes_view_layout': 'list'},
        );

        await _openMenu(tester);
        await tester.tap(find.text('Filter'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('notes_view_option_withReminders')),
        );
        await tester.pumpAndSettle();

        expect(find.text('Has reminder'), findsOneWidget);
        expect(find.text('No reminder'), findsNothing);

        await _openMenu(tester);
        expect(find.text('With reminders'), findsOneWidget);
      },
    );

    testWidgets(
      'opens as a popup anchored near the overflow menu button, not a '
      'bottom sheet rising from the bottom of the screen',
      (tester) async {
        await _pumpNotes(tester, [_note('a', title: 'Only note')]);
        final menuBottom = tester
            .getBottomLeft(find.byKey(const Key('notes_view_menu')))
            .dy;

        await _openMenu(tester);
        await tester.tap(find.text('Filter'));
        await tester.pumpAndSettle();

        final optionTop = tester
            .getTopLeft(find.byKey(const Key('notes_view_option_all')))
            .dy;

        // A bottom sheet's own first option would land near the bottom of
        // the 600pt-tall test surface (well past 400) regardless of where
        // the button that opened it sits; an anchored popup's first
        // option instead lands close beneath the menu button itself.
        expect(optionTop, lessThan(menuBottom + 150));
      },
    );

    testWidgets(
      'a filter that matches nothing shows a filter-specific empty message, '
      'not the "no notes yet" one',
      (tester) async {
        await _pumpNotes(tester, [
          _note('no-reminder', title: 'No reminder'),
        ]);

        await _openMenu(tester);
        await tester.tap(find.text('Filter'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('notes_view_option_withReminders')),
        );
        await tester.pumpAndSettle();

        expect(find.text('No notes match this filter.'), findsOneWidget);
        expect(find.textContaining('No notes yet'), findsNothing);
      },
    );
  });

  group('Layout', () {
    testWidgets(
      'defaults to the masonry card grid',
      (tester) async {
        await _pumpNotes(tester, [_note('a', title: 'Note')]);

        expect(find.byType(SliverMasonryGrid), findsOneWidget);
        expect(find.byType(SliverList), findsNothing);
      },
    );

    testWidgets(
      'choosing List switches to a single-column list of the same NoteCards',
      (tester) async {
        await _pumpNotes(tester, [
          _note('a', title: 'First'),
          _note('b', title: 'Second'),
        ]);

        await _openMenu(tester);
        await tester.tap(find.text('Layout'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('notes_view_option_list')));
        await tester.pumpAndSettle();

        expect(find.byType(SliverList), findsOneWidget);
        expect(find.byType(SliverMasonryGrid), findsNothing);
        expect(find.byType(NoteCard), findsNWidgets(2));
        // Full-width column: both cards share the same left edge.
        final cards = find.byType(NoteCard);
        expect(
          tester.getTopLeft(cards.at(0)).dx,
          tester.getTopLeft(cards.at(1)).dx,
        );
      },
    );

    testWidgets(
      'opens as a popup anchored near the overflow menu button, not a '
      'bottom sheet rising from the bottom of the screen',
      (tester) async {
        await _pumpNotes(tester, [_note('a', title: 'Only note')]);
        final menuBottom = tester
            .getBottomLeft(find.byKey(const Key('notes_view_menu')))
            .dy;

        await _openMenu(tester);
        await tester.tap(find.text('Layout'));
        await tester.pumpAndSettle();

        final optionTop = tester
            .getTopLeft(find.byKey(const Key('notes_view_option_card')))
            .dy;
        expect(optionTop, lessThan(menuBottom + 150));
      },
    );
  });

  group(
    'card grid reflow (see SliverMasonryGrid\'s key in _NoteGrid)',
    () {
      testWidgets(
        'the masonry grid is keyed on the current note order, so it gets '
        'a fresh key once that order changes (e.g. an edit bumping a note '
        'to the top under "last edited, newest first")',
        (tester) async {
          final notes = [
            _note('a', title: 'First'),
            _note('b', title: 'Second'),
            _note('c', title: 'Third'),
          ];
          final notifier = await _pumpNotes(tester, notes);

          final keyBefore = tester
              .widget<SliverMasonryGrid>(find.byType(SliverMasonryGrid))
              .key;

          // Same notes, same order - re-pumping shouldn't change the key.
          notifier.setNotes(List.of(notes));
          await tester.pumpAndSettle();
          expect(
            tester
                .widget<SliverMasonryGrid>(find.byType(SliverMasonryGrid))
                .key,
            keyBefore,
          );

          // "a" moves to the front - simulating exactly what happens when
          // editing the last-sorted note bumps its `editedAt` (and
          // `updated`) ahead of everything else (the screen re-sorts by
          // Note.lastEdited regardless of the raw list order passed in
          // here).
          final editTime = DateTime.now().add(const Duration(days: 1));
          final edited = notes[0].copyWith(
            updated: editTime,
            editedAt: editTime,
          );
          notifier.setNotes([edited, notes[1], notes[2]]);
          await tester.pumpAndSettle();

          expect(
            tester
                .widget<SliverMasonryGrid>(find.byType(SliverMasonryGrid))
                .key,
            isNot(keyBefore),
          );
        },
      );
    },
  );

  group('bottom safe-area padding (see _NoteGrid.bottomInset)', () {
    testWidgets(
      'the card grid\'s trailing padding grows to include the device\'s '
      'bottom safe-area inset, not just the fixed 8px margin, so the last '
      'row is not left unreachable behind an on-screen gesture/nav bar',
      (tester) async {
        await _pumpNotes(
          tester,
          [_note('a', title: 'Only note')],
          bottomInset: 40,
        );

        final padding =
            tester.widget<SliverPadding>(find.byType(SliverPadding)).padding
                as EdgeInsets;
        expect(padding.bottom, 48);
      },
    );

    testWidgets(
      'the list layout\'s trailing padding does the same',
      (tester) async {
        await _pumpNotes(
          tester,
          [_note('a', title: 'Only note')],
          initialPrefs: {'notes_view_layout': 'list'},
          bottomInset: 40,
        );

        final padding =
            tester.widget<SliverPadding>(find.byType(SliverPadding)).padding
                as EdgeInsets;
        expect(padding.bottom, 48);
      },
    );

    testWidgets(
      'with no safe-area inset (most desktop/emulator setups), the '
      'trailing padding stays at the plain 8px margin',
      (tester) async {
        await _pumpNotes(tester, [_note('a', title: 'Only note')]);

        final padding =
            tester.widget<SliverPadding>(find.byType(SliverPadding)).padding
                as EdgeInsets;
        expect(padding.bottom, 8);
      },
    );
  });

  group('Sort by', () {
    testWidgets(
      'choosing Title (A-Z) reorders the grid alphabetically',
      (tester) async {
        final now = DateTime.now();
        await _pumpNotes(tester, [
          _note('c', title: 'Cherry', updated: now),
          _note('a', title: 'Apple', updated: now.subtract(const Duration(days: 1))),
          _note('b', title: 'Banana', updated: now.subtract(const Duration(days: 2))),
        ]);

        await _openMenu(tester);
        await tester.tap(find.text('Sort by'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('notes_view_option_titleAZ')));
        await tester.pumpAndSettle();

        final titles = tester
            .widgetList<Text>(
              find.descendant(
                of: find.byType(NoteCard),
                matching: find.byType(Text),
              ),
            )
            .map((t) => t.data)
            .toList();
        expect(titles, ['Apple', 'Banana', 'Cherry']);
      },
    );

    testWidgets(
      'opens as a popup anchored near the overflow menu button, not a '
      'bottom sheet rising from the bottom of the screen',
      (tester) async {
        await _pumpNotes(tester, [_note('a', title: 'Only note')]);
        final menuBottom = tester
            .getBottomLeft(find.byKey(const Key('notes_view_menu')))
            .dy;

        await _openMenu(tester);
        await tester.tap(find.text('Sort by'));
        await tester.pumpAndSettle();

        final optionTop = tester
            .getTopLeft(
              find.byKey(const Key('notes_view_option_updatedNewest')),
            )
            .dy;
        expect(optionTop, lessThan(menuBottom + 150));
      },
    );
  });

  testWidgets(
    'choices survive rebuilding the screen (persisted via SharedPreferences)',
    (tester) async {
      final notes = [
        _note('a', title: 'First'),
        _note('b', title: 'Second'),
      ];
      await _pumpNotes(tester, notes);

      await _openMenu(tester);
      await tester.tap(find.text('Layout'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('notes_view_option_list')));
      await tester.pumpAndSettle();

      expect(find.byType(SliverList), findsOneWidget);

      // A fresh NotesScreen instance (e.g. after navigating away and back)
      // reads the same persisted choice back from SharedPreferences - a
      // brand-new ProviderContainer/notes provider, but deliberately not a
      // fresh SharedPreferences mock, so whatever setLayout above actually
      // persisted is still there to read back.
      final container2 = ProviderContainer(
        overrides: [notesProvider.overrideWith(() => _FakeNotesNotifier(notes))],
      );
      addTearDown(container2.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container2,
          child: const MaterialApp(home: NotesScreen()),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(SliverList), findsOneWidget);
      expect(find.byType(SliverMasonryGrid), findsNothing);
    },
  );
}

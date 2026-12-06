import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Color;

import 'package:flutter_app/src/editor/editor_controller.dart';
import 'package:flutter_app/src/editor/editor_preferences.dart';
import 'package:flutter_app/src/editor/tools.dart';
import 'package:flutter_app/src/rust/document/eraser.dart';
import 'package:flutter_app/src/services/library_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// Keeps the settings in memory and counts the writes.
class _MemoryStore implements PreferencesStore {
  Map<String, Object?>? saved;
  int writes = 0;

  @override
  Future<Map<String, Object?>?> read() async => saved;

  @override
  Future<void> write(Map<String, Object?> json) async {
    writes++;
    saved = jsonDecode(jsonEncode(json)) as Map<String, Object?>;
  }
}

void main() {
  late Directory tmp;
  late LibraryService library;
  late NotebookEntry notebook;
  late NotebookEntry whiteboard;
  late File settingsFile;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('easynotes_prefs');
    // The library and the settings live apart, like Documents\EasyNotes and %APPDATA%.
    final docs = await Directory('${tmp.path}/Documents/EasyNotes').create(recursive: true);
    library = LibraryService(docs);
    notebook = await library.createNotebook(docs, 'Lecture 4', NotebookTemplate.grid);
    whiteboard = await library.createNotebook(docs, 'Ideas', NotebookTemplate.whiteboard);
    settingsFile = File('${tmp.path}/AppData/${FilePreferencesStore.fileName}');
  });

  tearDown(() => tmp.delete(recursive: true));

  Future<EditorPreferences> startApp() => EditorPreferences.load(FilePreferencesStore(settingsFile));

  void expectDefaults(EditorPreferences prefs) {
    expect(prefs.tool, EditorTool.pen);
    for (final MapEntry(key: tool, value: brush) in kDefaultBrushes.entries) {
      expect(prefs.brushFor(tool), brush, reason: tool.name);
    }
    expect(prefs.stickyColor, kStickySwatches.first);
    expect(prefs.eraserMode, EraserMode.partial);
    expect(prefs.showPageGuides, isFalse);
    expect(prefs.holdToSnap, isTrue);
    expect(prefs.stylusOnly, isFalse);
    expect(prefs.stylusDetected, isFalse);
  }

  test('writing and input settings survive closing the notebook and restarting the app', () async {
    final prefs = await startApp();
    expectDefaults(prefs);
    var c = EditorController(entry: notebook, library: library, preferences: prefs);

    c.selectTool(EditorTool.highlighter);
    c.setColor(kHighlighterSwatches[2]);
    c.setWidth(30);
    c.selectTool(EditorTool.pencil);
    c.setColor(kInkSwatches[3]);
    c.setWidth(5);
    c.selectTool(EditorTool.stickyNote);
    c.setColor(kStickySwatches[4]);
    c.selectTool(EditorTool.eraser);
    c.setEraserMode(EraserMode.stroke);
    c.setWidth(40);
    c.selectTool(EditorTool.pen);
    c.setColor(kInkSwatches[1]);
    c.setWidth(4.5);
    c.setShowPageGuides(true);
    c.setHoldToSnap(false);
    expect(c.registerStylus(), isTrue);
    c.setAutoCorrect(true);
    c.dispose();

    // Reopening a notebook in the same run: nothing was lost with the controller.
    c = EditorController(entry: whiteboard, library: library, preferences: prefs);
    expect(c.tool, EditorTool.pen);
    expect(c.brushFor(EditorTool.pen).color, kInkSwatches[1]);
    expect(c.autoCorrect, isFalse, reason: 'shape auto-correct is off whenever a notebook opens');
    c.dispose();

    // The app is closed; it starts again later.
    await prefs.flush();
    prefs.dispose();
    expect(settingsFile.existsSync(), isTrue);
    expect(
      library.root.listSync(recursive: true).where((e) => e.uri.pathSegments.last == FilePreferencesStore.fileName),
      isEmpty,
      reason: 'device settings never land in the synced notebook folder',
    );
    expect(await library.readSettings(), isEmpty);

    final restarted = await startApp();
    c = EditorController(entry: whiteboard, library: library, preferences: restarted);
    expect(c.tool, EditorTool.pen);
    expect(c.activeColor, kInkSwatches[1]);
    expect(c.brushFor(EditorTool.pen), kDefaultBrushes[EditorTool.pen]!.copyWith(color: kInkSwatches[1], width: 4.5));
    expect(c.brushFor(EditorTool.pencil), kDefaultBrushes[EditorTool.pencil]!.copyWith(color: kInkSwatches[3], width: 5));
    expect(
      c.brushFor(EditorTool.highlighter),
      kDefaultBrushes[EditorTool.highlighter]!.copyWith(color: kHighlighterSwatches[2], width: 30),
      reason: 'the highlighter keeps its see-through opacity',
    );
    expect(c.brushFor(EditorTool.eraser).width, 40);
    expect(c.eraserRadius, 20);
    expect(c.eraserMode, EraserMode.stroke);
    expect(c.stickyColor, kStickySwatches[4]);
    expect(c.showPageGuides, isTrue);
    expect(c.holdToSnap, isFalse);
    expect(c.stylusDetected, isTrue);
    expect(c.stylusOnly, isTrue, reason: 'palm rejection stays on once a stylus was seen');
    expect(c.autoCorrect, isFalse);
    c.dispose();

    // Finger drawing chosen again after the stylus was seen: that is remembered too.
    restarted.setStylusOnly(false);
    await restarted.flush();
    restarted.dispose();
    final third = await startApp();
    expect(third.stylusDetected, isTrue);
    expect(third.stylusOnly, isFalse);
    expect(third.registerStylus(), isFalse, reason: 'a stylus seen before does not switch the mode back');
    expect(third.stylusOnly, isFalse);
    third.dispose();
  });

  test('every open notebook follows a change made in any of them', () async {
    final prefs = EditorPreferences();
    final a = EditorController(entry: notebook, library: library, preferences: prefs);
    final b = EditorController(entry: whiteboard, library: library, preferences: prefs);
    var notified = 0;
    b.addListener(() => notified++);

    a.selectTool(EditorTool.highlighter);
    a.setWidth(24);
    a.setStylusOnly(true);
    expect(b.tool, EditorTool.highlighter);
    expect(b.brushFor(EditorTool.highlighter).width, 24);
    expect(b.stylusOnly, isTrue);
    expect(notified, 3);

    a.setAutoCorrect(true);
    expect(b.autoCorrect, isFalse, reason: 'auto-correct belongs to one notebook');

    a.dispose();
    b.setColor(kInkSwatches[2]);
    expect(b.activeColor, kInkSwatches[2]);
    b.dispose();
    prefs.dispose();
  });

  test('a controller without shared preferences gets defaults of its own', () {
    final c = EditorController(entry: notebook, library: library);
    c.setWidth(9);
    expect(c.brushFor(EditorTool.pen).width, 9);
    c.dispose();
    final next = EditorController(entry: notebook, library: library);
    expect(next.brushFor(EditorTool.pen), kDefaultBrushes[EditorTool.pen]);
    next.dispose();
  });

  test('no settings file yet: defaults, and nothing is written until something changes', () async {
    final prefs = await startApp();
    expectDefaults(prefs);
    await prefs.flush();
    expect(settingsFile.existsSync(), isFalse);
    prefs.dispose();
  });

  test('a damaged settings file falls back to the defaults and is replaced on the next change', () async {
    settingsFile.parent.createSync(recursive: true);
    for (final damaged in ['{"tool": "highlighter", ', '', '[1, 2, 3]', 'null', '"pen"']) {
      settingsFile.writeAsStringSync(damaged);
      final prefs = await startApp();
      expectDefaults(prefs);
      prefs.dispose();
    }

    settingsFile.writeAsBytesSync([0xFF, 0xFE, 0x00, 0x7B]);
    final prefs = await startApp();
    expectDefaults(prefs);
    prefs.selectTool(EditorTool.pencil);
    await prefs.flush();
    prefs.dispose();
    final repaired = jsonDecode(settingsFile.readAsStringSync()) as Map<String, Object?>;
    expect(repaired['tool'], 'pencil');
    expect(File('${settingsFile.path}.tmp').existsSync(), isFalse, reason: 'written atomically');
  });

  test('values that are missing, of the wrong kind or out of range keep their defaults', () async {
    settingsFile.parent.createSync(recursive: true);
    settingsFile.writeAsStringSync(
      jsonEncode({
        'version': 99,
        'tool': 'laser pointer',
        'brushes': {
          'pen': {'color': 0xFF1E40AF, 'width': 1e9},
          'pencil': {'color': 'red', 'width': -3},
          'highlighter': {'color': 0x00FFEB3B, 'width': 'wide'},
          'eraser': 'big',
          'lasso': {'color': 0xFF000000, 'width': 4},
        },
        'stickyColor': 0x1FFFFFFFF,
        'eraserMode': 1,
        'showPageGuides': 'yes',
        'holdToSnap': false,
        'stylusOnly': null,
      }),
    );
    final prefs = await startApp();
    expect(prefs.tool, EditorTool.pen);
    expect(prefs.brushFor(EditorTool.pen).color, const Color(0xFF1E40AF));
    expect(prefs.brushFor(EditorTool.pen).width, widthRangeFor(EditorTool.pen).max, reason: 'clamped to the slider');
    expect(prefs.brushFor(EditorTool.pencil).color, kDefaultBrushes[EditorTool.pencil]!.color);
    expect(prefs.brushFor(EditorTool.pencil).width, widthRangeFor(EditorTool.pencil).min);
    expect(prefs.brushFor(EditorTool.highlighter), kDefaultBrushes[EditorTool.highlighter],
        reason: 'invisible ink is never restored');
    expect(prefs.brushFor(EditorTool.eraser), kDefaultBrushes[EditorTool.eraser]);
    expect(prefs.brushFor(EditorTool.lasso), prefs.brushFor(EditorTool.pen), reason: 'no brush for selection tools');
    expect(prefs.stickyColor, kStickySwatches.first);
    expect(prefs.eraserMode, EraserMode.partial);
    expect(prefs.showPageGuides, isFalse);
    expect(prefs.holdToSnap, isFalse, reason: 'the one valid flag is taken');
    expect(prefs.stylusOnly, isFalse);
    prefs.dispose();
  });

  testWidgets('changes are written shortly after they happen, once for a burst', (tester) async {
    final store = _MemoryStore();
    final prefs = await EditorPreferences.load(store);
    // Dragging the width slider.
    for (var w = 3.0; w <= 8; w += 0.25) {
      prefs.setBrush(EditorTool.pen, prefs.brushFor(EditorTool.pen).copyWith(width: w));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(store.writes, 0);
    await tester.pump(EditorPreferences.saveDelay);
    expect(store.writes, 1);
    expect((store.saved!['brushes']! as Map)['pen'], {'color': 0xFF1A1A1A, 'width': 8.0});

    // Choosing the tool it already has changes nothing, so nothing is written.
    prefs.selectTool(EditorTool.pen);
    await tester.pump(EditorPreferences.saveDelay * 2);
    expect(store.writes, 1);

    // Going to the background writes at once.
    prefs.setHoldToSnap(false);
    await prefs.flush();
    expect(store.writes, 2);
    expect(store.saved!['holdToSnap'], isFalse);
    await tester.pump(EditorPreferences.saveDelay * 2);
    expect(store.writes, 2, reason: 'the pending write was the one flushed');
    prefs.dispose();
  });

  testWidgets('a store that fails to write never breaks the editor', (tester) async {
    final prefs = EditorPreferences(store: _FailingStore());
    prefs.selectTool(EditorTool.eraser);
    await tester.pump(EditorPreferences.saveDelay);
    await prefs.flush();
    expect(prefs.tool, EditorTool.eraser);
    prefs.dispose();
  });
}

class _FailingStore implements PreferencesStore {
  @override
  Future<Map<String, Object?>?> read() async => null;

  @override
  Future<void> write(Map<String, Object?> json) => Future.error(const FileSystemException('disk full'));
}

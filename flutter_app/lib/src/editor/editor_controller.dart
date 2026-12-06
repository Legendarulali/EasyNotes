import 'dart:async';
import 'dart:io' show Directory;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/services.dart' show HapticFeedback;

import '../canvas/painters.dart';
import '../canvas/scene_cache.dart';
import '../canvas/stroke_renderer.dart';
import '../canvas/viewport.dart';
import '../rust/api/stroke_api.dart' as engine;
import '../rust/document.dart';
import '../rust/document/eraser.dart';
import '../rust/document/page.dart';
import '../rust/document/paper.dart';
import '../rust/export/pdf_exporter.dart';
import '../rust/geometry/point.dart';
import '../rust/geometry/sticky_note.dart';
import '../rust/geometry/stroke.dart';
import '../services/library_service.dart';
import '../services/pdf_backgrounds.dart';
import 'editor_preferences.dart';
import 'tools.dart';

/// In-flight transform of the selection (preview only; committed on pointer-up).
@immutable
class SelectionPreview {
  const SelectionPreview({required this.from, required this.to});

  /// Selection bounds when the gesture started.
  final Rect from;

  /// Target bounds.
  final Rect to;

  double get scaleX => from.width > 0.5 ? to.width / from.width : 1;
  double get scaleY => from.height > 0.5 ? to.height / from.height : 1;
  double get dx => to.left - from.left;
  double get dy => to.top - from.top;

  /// Applies `p' = to.topLeft + (p - from.topLeft) * scale` to [canvas].
  void applyTo(ui.Canvas canvas) {
    canvas.translate(to.left, to.top);
    canvas.scale(scaleX, scaleY);
    canvas.translate(-from.left, -from.top);
  }
}

/// In-flight move / resize of a sticky note.
@immutable
class NotePreview {
  const NotePreview(this.id, this.rect);
  final String id;
  final Rect rect;
}

/// Transient drawing feedback rendered by the live layer (repaints at pointer rate
/// without touching the committed scene layer).
class LiveLayer extends ChangeNotifier {
  CachedStroke? preview;
  final List<Offset> lasso = [];
  Rect? box;
  Offset? eraserCursor;
  double eraserRadius = 12;

  /// The view whose pointer the eraser cursor follows: a notebook shown in both panes of
  /// the split screen draws it only where the pointer is (`null`: every view).
  Object? eraserView;

  void setPreview(StrokeRender? r) {
    preview = r == null ? null : CachedStroke(r);
    notifyListeners();
  }

  void addLassoPoint(Offset p) {
    lasso.add(p);
    notifyListeners();
  }

  void setBox(Rect? r) {
    box = r;
    notifyListeners();
  }

  void setEraser(Offset? p, double radius, {Object? view}) {
    eraserCursor = p;
    eraserRadius = radius;
    eraserView = p == null ? null : view;
    notifyListeners();
  }

  void clear() {
    preview = null;
    lasso.clear();
    box = null;
    notifyListeners();
  }
}

/// The halves of the split editor. Without a split, the notebook is in [primary].
enum EditorPane {
  /// Left pane (the whole editor when it is not split).
  primary,

  /// Right pane of the split screen.
  secondary,
}

/// UI state of one open notebook + the bridge to the Rust engine. Every document
/// mutation goes through the engine and comes back as a render / [SceneDelta] that
/// patches [scene]. Edits are autosaved (debounced) into the notebook bundle.
///
/// Several controllers can be open at once (editor tabs, and two side by side in the
/// split screen). Each owns an engine *slot*; the engine edits one document at a time, so
/// every engine call here first points it at this notebook ([_bind]), and the async ones
/// (load, save, export) name the slot explicitly.
///
/// The same notebook can be shown in both panes: there is still one document, one scene
/// and one undo history, seen through two [Viewport]s ([viewOf]) that scroll and zoom
/// independently.
///
/// Tools, brushes and the input mode are the app-wide [preferences], shared by every open
/// notebook and kept between runs; shape auto-correct is this notebook's own (off when it
/// opens).
class EditorController extends ChangeNotifier {
  /// Without [preferences], the controller gets defaults of its own that are not saved.
  EditorController({required this._entry, required this.library, EditorPreferences? preferences})
    : _ownsPreferences = preferences == null,
      preferences = preferences ?? EditorPreferences() {
    PencilGrain.ensureLoaded().then((_) {
      if (!_disposed) scene.markDirty();
    });
    viewport.onReachEnd = _appendPageNear;
    _guidesShown = this.preferences.showPageGuides;
    this.preferences.addListener(_preferencesChanged);
  }

  static const Duration autosaveDelay = Duration(seconds: 2);

  /// Slot 0 is the engine's scratch document; tabs count up from 1.
  static int _nextSlot = 1;

  final LibraryService library;
  NotebookEntry _entry;

  /// Writing and input settings shared by all notebooks (see [EditorPreferences]).
  final EditorPreferences preferences;
  final bool _ownsPreferences;

  /// This notebook's document in the engine ([engine.activateDocument]).
  final int _slot = _nextSlot++;

  /// The engine holds this notebook's document ([dispose] frees it).
  bool _installed = false;

  final SceneCache scene = SceneCache();

  /// View of the left pane (the only one without a split screen).
  final Viewport viewport = Viewport();

  /// View of the right pane, created when the notebook first appears there.
  Viewport? _secondaryView;
  final LiveLayer live = LiveLayer();
  final ValueNotifier<SelectionPreview?> selectionPreview = ValueNotifier(null);
  final ValueNotifier<NotePreview?> notePreview = ValueNotifier(null);

  /// Device pixels per logical pixel (set by the canvas; drives PDF raster resolution).
  double devicePixelRatio = 1;

  /// Shows a transient message (wired to a snackbar by the screen).
  void Function(String message)? onMessage;

  /// Called after edits were written to disk (e.g. to mark the cloud backup as pending).
  VoidCallback? onSaved;

  // Document.
  DocumentKind _kind = DocumentKind.notebook;
  List<CanvasPage> _pages = const [];
  PdfBackgrounds? _pdf;
  int _pdfPageCount = 0;
  bool _opened = false;
  Object? _openError;
  int _savedRevision = -1;
  int _thumbnailRevision = -1;
  Future<void> _saveChain = Future.value();
  Timer? _autosave;
  bool _disposed = false;

  // Paper.
  PaperStyle _paperStyle = PaperStyle.dictando;
  PaperSpec _paperSpec = const PaperSpec(
    kind: PaperKind.plain,
    background: 0xFFFFFFFF,
    lineColor: 0,
    spacing: 0,
    lineWidth: 0,
    firstLineY: 0,
    marginX: 0,
    marginColor: 0,
  );
  /// Shape snapping on pen-up is opt-in: every notebook opens with it off (magic-wand
  /// toggle, not one of the saved [preferences]).
  bool _autoCorrect = false;

  List<String> _selectedIds = const [];
  Rect? _selectionBounds;
  bool _hasClipboard = false;
  bool _canUndo = false;
  bool _canRedo = false;

  /// [EditorPreferences.showPageGuides] as [pageGuides] last followed it.
  bool _guidesShown = false;

  /// Whiteboards with [showPageGuides] on: the part of the canvas each exported PDF page
  /// shows, in page order (empty otherwise). Updated after every edit.
  final ValueNotifier<List<Rect>> pageGuides = ValueNotifier(const []);

  // ------------------------------------------------------------------ getters

  NotebookEntry get entry => _entry;
  String get title => _entry.name;
  bool get isOpen => _opened;
  Object? get openError => _openError;
  DocumentKind get kind => _kind;
  bool get isPaged => _kind != DocumentKind.whiteboard;
  List<CanvasPage> get pages => _pages;
  PdfBackgrounds? get pdfBackgrounds => _pdf;

  EditorTool get tool => preferences.tool;
  EraserMode get eraserMode => preferences.eraserMode;
  PaperStyle get paperStyle => _paperStyle;
  PaperSpec get paperSpec => _paperSpec;
  bool get autoCorrect => _autoCorrect;
  bool get stylusOnly => preferences.stylusOnly;
  bool get stylusDetected => preferences.stylusDetected;

  /// "Draw and hold": holding the pen still at the end of a stroke snaps it to a shape.
  bool get holdToSnap => preferences.holdToSnap;
  List<String> get selectedIds => _selectedIds;
  Rect? get selectionBounds => _selectionBounds;
  bool get hasSelection => _selectedIds.isNotEmpty;
  bool get hasClipboard => _hasClipboard;
  Color get stickyColor => preferences.stickyColor;

  /// Whether [undo] / [redo] would change the document (drives the toolbar buttons).
  bool get canUndo => _canUndo;
  bool get canRedo => _canRedo;

  /// Brush of the given tool (ink tools and eraser).
  BrushSettings brushFor(EditorTool t) => preferences.brushFor(t);

  /// Colour shown as "current" in the palette for the active tool.
  Color get activeColor => tool == EditorTool.stickyNote ? stickyColor : brushFor(tool).color;

  /// The single selected sticky note, if the selection is exactly one note.
  StickyNote? get singleSelectedNote => _selectedIds.length == 1 ? scene.note(_selectedIds.first) : null;

  /// The selected strokes and shapes (sticky notes left out).
  List<StrokeRender> get selectedStrokes => [for (final id in _selectedIds) ?scene.stroke(id)?.render];

  /// Dotted lines where the PDF pages of a whiteboard will end ([pageGuides]).
  bool get showPageGuides => preferences.showPageGuides;

  /// The view of [pane]: each pane of the split screen scrolls and zooms on its own, even
  /// when both show this notebook.
  Viewport viewOf(EditorPane pane) => switch (pane) {
    EditorPane.primary => viewport,
    EditorPane.secondary => _secondaryView ??= _newSecondaryView(),
  };

  Iterable<Viewport> get _views => [viewport, ?_secondaryView];

  Viewport _newSecondaryView() {
    final view = Viewport(insets: viewport.insets)..onReachEnd = _appendPageNear;
    _applyExtent(view);
    _startLikePrimary(view);
    return view;
  }

  /// Puts the right pane's view where the left one is (fitted to its pane once laid out):
  /// "split" on a notebook starts with the same page twice.
  void alignSecondaryView() => _startLikePrimary(viewOf(EditorPane.secondary));

  void _startLikePrimary(Viewport view) {
    view.showSameAs(viewport);
    view.fitWhenLaidOut(top: viewport.offset.dy);
  }

  /// 0-based page under world Y (`null` for whiteboards).
  int? pageIndexAt(double y) {
    if (!isPaged || _pages.isEmpty) return null;
    return firstPageAt(_pages, y).clamp(0, _pages.length - 1);
  }

  // ------------------------------------------------------------------ lifecycle

  /// Loads the notebook into the engine (or creates / imports it the first time) and makes
  /// it the document the engine works on.
  Future<void> open() async {
    try {
      final doc = _entry.documentFile;
      final pdfFile = _entry.isPdf ? _entry.pdfFile : null;
      final exists = await doc.exists();
      final DocumentInfo info;
      if (exists) {
        info = await engine.loadDocument(slot: _slot, path: doc.path, pdfPath: pdfFile?.path);
      } else if (pdfFile != null) {
        info = await engine.importPdf(slot: _slot, path: pdfFile.path);
      } else {
        info = engine.newDocument(slot: _slot, kind: _entry.meta.kind, paper: _entry.meta.paper);
      }
      _installed = true;
      if (_disposed) {
        // The tab was closed while loading: the load finished afterwards, free it again.
        engine.closeDocument(slot: _slot);
        return;
      }
      engine.activateDocument(slot: _slot);
      _applyInfo(info);
      _savedRevision = exists ? info.revision : -1;
      _loadScene();
      _hasClipboard = engine.hasClipboard();
      _pdfPageCount = info.pdfPageCount;
      if (pdfFile != null && _pdfPageCount > 0) {
        _pdf = PdfBackgrounds(pdfFile.path)..open();
      }
      _opened = true;
      // Page guides switched on (in another whiteboard, or before a restart) show at once.
      _refreshPageGuides();
      viewport.fitWhenLaidOut();
    } catch (e) {
      _openError = e;
    }
    if (!_disposed) notifyListeners();
  }

  /// Points the engine at this notebook. `false` until it is open (and after disposal).
  /// Every synchronous engine call is preceded by it: another tab may have used the engine
  /// in between (a background autosave, closing a tab).
  bool _bind() => _opened && !_disposed && engine.activateDocument(slot: _slot);

  /// The tab became visible: the engine works on this notebook again, and the clipboard
  /// (shared by all tabs) may have changed meanwhile.
  void resume() {
    if (!_bind()) return;
    _hasClipboard = engine.hasClipboard();
    _refreshHistory();
    notifyListeners();
  }

  /// The tab is being hidden (another tab or the library takes over): drops what an
  /// in-flight gesture was previewing, closes an open undo group and writes pending edits.
  /// Undo history, selection and viewport stay as they are.
  Future<void> suspend({bool thumbnail = false}) {
    _cancelHold();
    if (_bind()) {
      engine.cancelStroke();
      engine.endHistoryGroup();
      _refreshHistory();
    }
    live.clear();
    selectionPreview.value = null;
    notePreview.value = null;
    return save(thumbnail: thumbnail);
  }

  /// Before the library renames or moves this notebook (or a folder containing it): writes
  /// pending edits and lets go of the imported PDF (Windows cannot rename a folder while a
  /// file inside it is open). Follow up with [relocate].
  Future<void> releaseFiles() async {
    await save(thumbnail: true);
    _pdf?.dispose();
    _pdf = null;
  }

  /// The notebook now lives in [dir] (after a rename / move; pass the old folder if that
  /// failed). Reopens the PDF released by [releaseFiles].
  void relocate(Directory dir) {
    if (_disposed) return;
    _entry = NotebookEntry(dir, _entry.meta);
    if (_opened && _entry.isPdf && _pdfPageCount > 0 && _pdf == null) {
      _pdf = PdfBackgrounds(_entry.pdfFile.path)..open();
    }
    scene.markDirty();
    notifyListeners();
  }

  /// Saves pending edits (serialised: concurrent calls queue up). With [thumbnail], also
  /// refreshes the home-screen preview.
  Future<void> save({bool thumbnail = false}) {
    _autosave?.cancel();
    return _saveChain = _saveChain.then((_) => _save(thumbnail));
  }

  Future<void> _save(bool thumbnail) async {
    if (!_bind()) return;
    try {
      final revision = engine.documentRevision();
      if (revision != _savedRevision) {
        final report = await engine.saveDocument(slot: _slot, path: _entry.documentFile.path);
        _savedRevision = report.revision;
        final meta = _entry.meta.copyWith(paper: _paperStyle, pageCount: _pages.length, modified: DateTime.now());
        await library.writeMeta(_entry, meta);
        // Keep the current folder: the notebook may have been moved meanwhile ([relocate]).
        _entry = NotebookEntry(_entry.dir, meta);
        onSaved?.call();
      }
      // Unchanged since the last preview: skip it (every open tab is saved like this
      // whenever the library is shown).
      if (thumbnail && !_disposed && revision != _thumbnailRevision) {
        final png = await renderThumbnail(this);
        if (png != null) {
          await _entry.thumbnailFile.writeAsBytes(png, flush: true);
          _thumbnailRevision = revision;
        }
      }
    } catch (e) {
      onMessage?.call('Could not save "${_entry.name}": $e');
    }
  }

  /// Final save (with thumbnail) before the tab closes. Blank pages that were only created
  /// by scrolling down (nothing written on them) are dropped first, so browsing does not
  /// leave a trail of empty pages in the notebook and its PDF export. The document stays
  /// in the engine until [dispose].
  Future<void> close() {
    if (_bind()) {
      engine.endHistoryGroup();
      if (isPaged && engine.trimTrailingBlankPages() > 0) _setPages(engine.documentPages());
    }
    return save(thumbnail: true);
  }

  /// After every document change: schedule the autosave (which also marks the cloud
  /// backup as pending once written) and refresh the undo / redo state.
  void _edited() {
    _autosave?.cancel();
    _autosave = Timer(autosaveDelay, save);
    _refreshHistory();
    if (showPageGuides) _refreshPageGuides();
  }

  void _refreshHistory() {
    final canUndo = engine.canUndo();
    final canRedo = engine.canRedo();
    if (canUndo == _canUndo && canRedo == _canRedo) return;
    _canUndo = canUndo;
    _canRedo = canRedo;
    notifyListeners();
  }

  // ------------------------------------------------------------------ undo / redo

  /// Reverts the last edit (stroke, erase, selection move / resize / duplicate / cut /
  /// paste / delete, sticky-note change, clear). No-op when there is nothing to undo.
  void undo() => _applyHistoryStep(_bind() ? engine.undo() : null);

  /// Re-applies the last undone edit.
  void redo() => _applyHistoryStep(_bind() ? engine.redo() : null);

  void _applyHistoryStep(SceneDelta? delta) {
    if (delta == null) return;
    selectionPreview.value = null;
    notePreview.value = null;
    scene.applyDelta(delta, restoreOrder: true);
    _syncPages(delta.pageCount);
    _applySelection(delta.selection);
    _edited();
  }

  /// Merges the following edits into one undo step until [endHistoryGroup] (gestures
  /// made of many engine calls).
  void beginHistoryGroup() {
    if (_bind()) engine.beginHistoryGroup();
  }

  void endHistoryGroup() {
    if (!_bind()) return;
    engine.endHistoryGroup();
    _refreshHistory();
  }

  void _applyInfo(DocumentInfo info) {
    _kind = info.kind;
    _paperStyle = info.paper;
    _paperSpec = engine.paperSpec(style: info.paper);
    _setPages(info.pages);
  }

  void _setPages(List<CanvasPage> pages) {
    _pages = pages;
    // A page appended through one pane extends the other one's scroll range too.
    _views.forEach(_applyExtent);
    scene.markDirty();
  }

  void _applyExtent(Viewport view) {
    if (isPaged && _pages.isNotEmpty) {
      final last = _pages.last;
      view.setContentExtent(width: last.width, height: last.top + last.height);
    } else {
      view.setContentExtent();
    }
  }

  /// Refreshes the page list when an edit appended pages.
  void _syncPages(int count) {
    if (isPaged && count != _pages.length) _setPages(engine.documentPages());
  }

  /// Continuous scroll / writing: when [y] (bottom of the visible area, or the pen) gets
  /// within [Viewport.appendMargin] of the bottom of the last page, the engine appends
  /// page N + 1 directly beneath page N.
  void _appendPageNear(double y) {
    if (!isPaged || !_bind()) return;
    final page = engine.appendPageIfNearEnd(y: y, margin: Viewport.appendMargin);
    if (page == null) {
      if (!_pageLimitShown && _pages.length >= engine.maxPageCount()) {
        _pageLimitShown = true;
        onMessage?.call('Page limit reached.');
      }
      return;
    }
    _setPages([..._pages, page]);
    _edited();
    notifyListeners();
  }

  bool _pageLimitShown = false;

  // ------------------------------------------------------------------ settings

  /// The shared [preferences] changed (here or in another tab): every notebook follows.
  void _preferencesChanged() {
    if (_disposed) return;
    if (preferences.showPageGuides != _guidesShown) {
      _guidesShown = preferences.showPageGuides;
      _refreshPageGuides();
    }
    notifyListeners();
  }

  void selectTool(EditorTool t) {
    if (t == tool) return;
    if (!t.isSelection && hasSelection) clearSelection(notify: false);
    live.setEraser(null, live.eraserRadius);
    preferences.selectTool(t);
  }

  void setEraserMode(EraserMode m) => preferences.setEraserMode(m);

  /// Colour of the active tool (the sticky-note colour for the sticky-note tool).
  void setColor(Color c) {
    if (tool == EditorTool.stickyNote) {
      preferences.setStickyColor(c);
    } else {
      preferences.setBrush(tool, brushFor(tool).copyWith(color: c));
    }
  }

  /// Width of the active ink tool or the eraser.
  void setWidth(double w) => preferences.setBrush(tool, brushFor(tool).copyWith(width: w));

  void setPaperStyle(PaperStyle s) {
    if (s == _paperStyle || !_bind()) return;
    _applyInfo(engine.setPaperStyle(style: s));
    _edited();
    notifyListeners();
  }

  void setAutoCorrect(bool v) {
    _autoCorrect = v;
    notifyListeners();
  }

  /// Shows or hides the whiteboards' page-boundary guides (where the PDF export will
  /// start each page). Has no effect on notebooks, which have real pages.
  void setShowPageGuides(bool v) => preferences.setShowPageGuides(v);

  void _refreshPageGuides() {
    if (!showPageGuides || isPaged || !_bind()) {
      if (pageGuides.value.isNotEmpty) pageGuides.value = const [];
      return;
    }
    pageGuides.value = [for (final r in engine.whiteboardPageGuides()) r.toRect()];
  }

  /// Turns "draw and hold" shape snapping on or off (every notebook).
  void setHoldToSnap(bool v) => preferences.setHoldToSnap(v);

  void setStylusOnly(bool v) => preferences.setStylusOnly(v);

  /// First stylus contact switches to "stylus draws, fingers navigate" (palm rejection),
  /// in every notebook and from then on. Returns `true` the first time a stylus is seen.
  bool registerStylus() => preferences.registerStylus();

  // ------------------------------------------------------------------ scene

  /// Reloads the whole scene from the engine.
  void loadScene() {
    if (_bind()) _loadScene();
  }

  void _loadScene() {
    final snapshot = engine.getScene();
    scene.load(snapshot);
    _applySelection(snapshot.selection);
  }

  /// Removes all strokes and notes (pages, paper and imported PDF stay).
  void clearPage() {
    if (!_bind()) return;
    engine.resetDocument();
    selectionPreview.value = null;
    notePreview.value = null;
    live.clear();
    _loadScene();
    _edited();
    notifyListeners();
  }

  // ------------------------------------------------------------------ drawing

  /// Starts a stroke at [world]. [scale] is the zoom of the pane it is drawn in (screen
  /// pixels per world unit): "draw and hold" judges the pen's stillness on screen.
  void beginStroke(EditorTool tool, Offset world, double pressure, {double scale = 1}) {
    if (!_bind()) return;
    _cancelHold();
    _strokeScale = scale;
    final t = tool.engineTool ?? ToolType.pen;
    engine.beginStroke(tool: t, brush: brushFor(tool).toEngine());
    addPoint(world, pressure);
  }

  void addPoint(Offset world, double pressure) {
    if (!_bind()) return;
    final point = StrokePoint(x: world.dx, y: world.dy, pressure: pressure);
    if (holdToSnap) {
      _scheduleHold(engine.addTimedPoint(point: point, timeMs: _holdNow, pxPerUnit: _strokeScale));
    } else {
      engine.addPoint(point: point);
    }
    live.setPreview(engine.currentStrokePreview());
    // Writing into the last 50 units of the last page opens the next page under the pen.
    final end = viewport.contentHeight;
    if (isPaged && end != null && world.dy >= end - Viewport.appendMargin) _appendPageNear(world.dy);
  }

  /// Commits the stroke. With [autoCorrect] on, shape snapping happens inside this call,
  /// so the snapped shape is what the next frame shows; a stroke a held pen already
  /// snapped is committed as that shape either way.
  void finishStroke(EditorTool tool) {
    _cancelHold();
    if (!_bind()) return;
    final t = tool.engineTool ?? ToolType.pen;
    final render = engine.finishStroke(tool: t, autoCorrect: _autoCorrect);
    live.setPreview(null);
    if (render == null) return;
    scene.addStroke(render);
    _syncPages(engine.pageCount());
    _edited();
  }

  void cancelStroke() {
    _cancelHold();
    if (_bind()) engine.cancelStroke();
    live.setPreview(null);
  }

  // ------------------------------------------------------------------ draw and hold

  /// Clock of "draw and hold" in milliseconds: sample times and the check after a hold
  /// are read from the same one (pointer timestamps come from another clock).
  static final Stopwatch _holdClock = Stopwatch()..start();
  static double get _holdNow => _holdClock.elapsedMicroseconds / 1000;

  /// Zoom of the pane the stroke in progress is drawn in.
  double _strokeScale = 1;

  /// When (on [_holdNow]'s clock) the pen will have been held still long enough to snap,
  /// as the engine last said; `null` when there is nothing to try.
  double? _holdDue;
  Timer? _holdTimer;

  /// Keeps one timer for the hold: a pen that keeps moving only pushes [_holdDue] later
  /// (the timer then fires early and waits again), a still pen sends no samples at all.
  void _scheduleHold(double? due) {
    _holdDue = due;
    if (due == null) {
      _holdTimer?.cancel();
      _holdTimer = null;
      return;
    }
    _holdTimer ??= Timer(_untilHold(due), _onHoldTimer);
  }

  static Duration _untilHold(double due) => Duration(microseconds: math.max(0, ((due - _holdNow) * 1000).ceil()));

  void _onHoldTimer() {
    _holdTimer = null;
    final due = _holdDue;
    if (due == null || _disposed) return;
    if (_holdNow < due) {
      _holdTimer = Timer(_untilHold(due), _onHoldTimer);
      return;
    }
    _holdDue = null;
    if (!_bind()) return;
    final render = engine.snapHeldStroke(timeMs: _holdNow);
    if (render == null) return;
    // The clean shape replaces the ink under the pen; lifting it keeps the shape.
    live.setPreview(render);
    unawaited(HapticFeedback.selectionClick().catchError((Object _) {}));
  }

  void _cancelHold() {
    _holdTimer?.cancel();
    _holdTimer = null;
    _holdDue = null;
  }

  double get eraserRadius => brushFor(EditorTool.eraser).width / 2;

  /// Erases along the eraser's movement from [from] to [to] with the current mode. The
  /// eraser cursor is drawn in [view] (the pane the pointer is in).
  void eraseAlong(Offset from, Offset to, {Viewport? view}) {
    if (!_bind()) return;
    final delta = engine.eraseAlong(
      x0: from.dx,
      y0: from.dy,
      x1: to.dx,
      y1: to.dy,
      radius: eraserRadius,
      mode: eraserMode,
    );
    live.setEraser(to, eraserRadius, view: view);
    if (delta.removedIds.isEmpty && delta.upsertedStrokes.isEmpty) return;
    scene.applyDelta(delta);
    final bounds = delta.selection.bounds?.toRect();
    if (!listEquals(delta.selection.ids, _selectedIds) || bounds != _selectionBounds) {
      _applySelection(delta.selection);
    }
    _edited();
  }

  // ------------------------------------------------------------------ selection

  void _applySelection(SelectionInfo info, {bool notify = true}) {
    _selectedIds = info.ids;
    _selectionBounds = info.bounds?.toRect();
    if (notify) notifyListeners();
  }

  void _applyDelta(SceneDelta delta) {
    scene.applyDelta(delta);
    _syncPages(delta.pageCount);
    _applySelection(delta.selection);
    _edited();
  }

  void selectLasso(List<Offset> polygon) {
    if (!_bind()) return;
    final flat = <double>[
      for (final p in polygon) ...[p.dx, p.dy],
    ];
    engine.selectInLasso(polygon: flat);
    _applySelection(engine.getSelection());
  }

  void selectBox(Rect r) {
    if (!_bind()) return;
    engine.selectInRegion(
      rect: ViewportRect(left: r.left, top: r.top, right: r.right, bottom: r.bottom),
    );
    _applySelection(engine.getSelection());
  }

  void selectAt(Offset world, double tolerance) {
    if (!_bind()) return;
    engine.selectAt(x: world.dx, y: world.dy, tolerance: tolerance);
    _applySelection(engine.getSelection());
  }

  void clearSelection({bool notify = true}) {
    if (_bind()) engine.clearSelection();
    _applySelection(const SelectionInfo(ids: []), notify: notify);
  }

  void commitTransform(SelectionPreview p) {
    selectionPreview.value = null;
    if (p.from == p.to || !_bind()) return;
    _applyDelta(engine.transformSelection(scaleX: p.scaleX, scaleY: p.scaleY, dx: p.dx, dy: p.dy));
  }

  void duplicateSelection() {
    if (hasSelection && _bind()) _applyDelta(engine.duplicateSelection());
  }

  /// Gives the selected strokes and shapes [color] (one undo step; sticky notes keep
  /// theirs). The selection stays, so another colour can be tried right away.
  void recolorSelection(Color color) {
    if (selectedStrokes.isNotEmpty && _bind()) _applyDelta(engine.recolorSelection(color: color.toARGB32()));
  }

  /// Sets the selection without asking the engine (widget tests).
  @visibleForTesting
  void debugSetSelection(List<String> ids) => _applySelection(SelectionInfo(ids: ids));

  void copySelection() {
    if (!_bind()) return;
    _hasClipboard = engine.copySelection() > 0;
    notifyListeners();
  }

  void cutSelection() {
    if (!hasSelection || !_bind()) return;
    _applyDelta(engine.cutSelection());
    _hasClipboard = engine.hasClipboard();
    notifyListeners();
  }

  void deleteSelection() {
    if (hasSelection && _bind()) _applyDelta(engine.deleteSelection());
  }

  void pasteAt(Offset worldCenter) {
    if (!_hasClipboard || !_bind()) return;
    _applyDelta(engine.pasteClipboard(centerX: worldCenter.dx, centerY: worldCenter.dy));
  }

  // ------------------------------------------------------------------ sticky notes

  StickyNote? noteAt(Offset world) => _bind() ? engine.stickyNoteAt(x: world.dx, y: world.dy) : null;

  /// Only called while the notebook is open (the canvas exists only then).
  StickyNote createNote(Offset world) {
    _bind();
    final note = engine.createStickyNote(
      x: world.dx,
      y: world.dy,
      width: 200,
      height: 150,
      color: stickyColor.toARGB32(),
      text: '',
    );
    scene.upsertNote(note);
    _syncPages(engine.pageCount());
    _edited();
    return note;
  }

  void updateNote(StickyNote note) {
    if (!_bind()) return;
    final updated = engine.updateStickyNote(note: note);
    if (updated == null) return;
    scene.upsertNote(updated);
    _syncPages(engine.pageCount());
    if (_selectedIds.contains(updated.id)) _applySelection(engine.getSelection());
    _edited();
  }

  void deleteNote(String id) {
    if (_bind()) _applyDelta(engine.deleteItems(ids: [id]));
  }

  // ------------------------------------------------------------------ export

  Future<PdfExportReport> exportPdf(String path) => engine.exportToPdf(slot: _slot, path: path);

  @override
  void dispose() {
    _disposed = true;
    _autosave?.cancel();
    _cancelHold();
    preferences.removeListener(_preferencesChanged);
    if (_ownsPreferences) preferences.dispose();
    // Frees the engine document (with its undo history). Unsaved edits are gone: call
    // [close] first to keep them.
    if (_installed) engine.closeDocument(slot: _slot);
    for (final view in _views) {
      view
        ..onReachEnd = null
        ..dispose();
    }
    _pdf?.dispose();
    scene.dispose();
    live.dispose();
    selectionPreview.dispose();
    notePreview.dispose();
    pageGuides.dispose();
    super.dispose();
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:path_provider/path_provider.dart';

import '../rust/document/eraser.dart';
import 'tools.dart';

/// The writing and input settings every notebook and whiteboard shares, kept between app
/// runs: the active tool, each tool's colour and width (pen, pencil, highlighter, eraser),
/// the sticky-note colour, the eraser mode, whiteboard page guides, "draw and hold" shape
/// snapping, and the input mode (whether a stylus was seen, stylus-only drawing).
///
/// Shape auto-correct (the magic wand) is deliberately not one of them: it is off whenever
/// a notebook opens.
///
/// One instance is shared by all open [EditorController]s, so a change made in one tab or
/// pane applies everywhere at once. Changes are written to [store] shortly after they
/// happen ([saveDelay]: dragging a width slider writes once) and right away on [flush].
class EditorPreferences extends ChangeNotifier {
  /// Defaults; with a [store], changes are saved there.
  EditorPreferences({this.store});

  /// The settings saved in [store]. Anything missing, unreadable or out of range keeps
  /// its default (a damaged file never stops the app from starting).
  static Future<EditorPreferences> load(PreferencesStore store) async {
    final prefs = EditorPreferences(store: store);
    try {
      final saved = await store.read();
      if (saved != null) prefs._restore(saved);
    } catch (e) {
      debugPrint('Editor settings unreadable, using the defaults: $e');
    }
    return prefs;
  }

  final PreferencesStore? store;

  static const Duration saveDelay = Duration(milliseconds: 400);

  /// Version of the saved format.
  static const int formatVersion = 1;

  EditorTool _tool = EditorTool.pen;
  final Map<EditorTool, BrushSettings> _brushes = Map.of(kDefaultBrushes);
  Color _stickyColor = kStickySwatches.first;
  EraserMode _eraserMode = EraserMode.partial;
  bool _showPageGuides = false;
  bool _holdToSnap = true;
  bool _stylusOnly = false;
  bool _stylusDetected = false;

  Timer? _saveTimer;
  bool _dirty = false;
  Future<void> _writing = Future.value();

  EditorTool get tool => _tool;
  EraserMode get eraserMode => _eraserMode;
  Color get stickyColor => _stickyColor;

  /// Dotted lines where a whiteboard's PDF pages will end.
  bool get showPageGuides => _showPageGuides;

  /// "Draw and hold": holding the pen still at the end of a stroke snaps it to a shape.
  bool get holdToSnap => _holdToSnap;

  /// Stylus draws, fingers pan and zoom (palm rejection).
  bool get stylusOnly => _stylusOnly;

  /// A stylus has been used on this device.
  bool get stylusDetected => _stylusDetected;

  /// Colour and width of an ink tool or the eraser (the pen's for other tools).
  BrushSettings brushFor(EditorTool t) => _brushes[t] ?? _brushes[EditorTool.pen]!;

  void selectTool(EditorTool t) {
    if (t == _tool) return;
    _tool = t;
    _changed();
  }

  /// Sets [tool]'s colour and width (ink tools and the eraser; others are ignored).
  void setBrush(EditorTool tool, BrushSettings brush) {
    if (!_brushes.containsKey(tool) || _brushes[tool] == brush) return;
    _brushes[tool] = brush;
    _changed();
  }

  void setStickyColor(Color c) {
    if (c == _stickyColor) return;
    _stickyColor = c;
    _changed();
  }

  void setEraserMode(EraserMode m) {
    if (m == _eraserMode) return;
    _eraserMode = m;
    _changed();
  }

  void setShowPageGuides(bool v) {
    if (v == _showPageGuides) return;
    _showPageGuides = v;
    _changed();
  }

  void setHoldToSnap(bool v) {
    if (v == _holdToSnap) return;
    _holdToSnap = v;
    _changed();
  }

  void setStylusOnly(bool v) {
    if (v == _stylusOnly) return;
    _stylusOnly = v;
    _changed();
  }

  /// First stylus contact switches to "stylus draws, fingers navigate" (palm rejection),
  /// remembered from then on. Returns `true` the first time a stylus is seen.
  bool registerStylus() {
    if (_stylusDetected) return false;
    _stylusDetected = true;
    _stylusOnly = true;
    _changed();
    return true;
  }

  void _changed() {
    notifyListeners();
    if (store == null) return;
    _dirty = true;
    _saveTimer?.cancel();
    _saveTimer = Timer(saveDelay, () => unawaited(flush()));
  }

  /// Writes unsaved changes now (the app is going to the background or closing).
  Future<void> flush() {
    _saveTimer?.cancel();
    _saveTimer = null;
    final store = this.store;
    if (store == null || !_dirty) return _writing;
    _dirty = false;
    final json = toJson();
    return _writing = _writing.then((_) => store.write(json)).catchError((Object e) {
      debugPrint('Could not save the editor settings: $e');
    });
  }

  Map<String, Object?> toJson() => {
    'version': formatVersion,
    'tool': _tool.name,
    'brushes': {
      for (final MapEntry(key: tool, value: brush) in _brushes.entries)
        tool.name: {'color': brush.color.toARGB32(), 'width': brush.width},
    },
    'stickyColor': _stickyColor.toARGB32(),
    'eraserMode': _eraserMode.name,
    'showPageGuides': _showPageGuides,
    'holdToSnap': _holdToSnap,
    'stylusOnly': _stylusOnly,
    'stylusDetected': _stylusDetected,
  };

  /// Takes over every valid value in [json]; leaves the rest at its default.
  void _restore(Map<String, Object?> json) {
    T? byName<T extends Enum>(List<T> values, Object? name) => values.where((v) => v.name == name).firstOrNull;
    bool? flag(String key) => json[key] is bool ? json[key]! as bool : null;

    _tool = byName(EditorTool.values, json['tool']) ?? _tool;
    final brushes = json['brushes'];
    if (brushes is Map) {
      for (final tool in kDefaultBrushes.keys) {
        final saved = brushes[tool.name];
        if (saved is! Map) continue;
        _brushes[tool] = _brushes[tool]!.copyWith(color: _color(saved['color']), width: _width(tool, saved['width']));
      }
    }
    _stickyColor = _color(json['stickyColor']) ?? _stickyColor;
    _eraserMode = byName(EraserMode.values, json['eraserMode']) ?? _eraserMode;
    _showPageGuides = flag('showPageGuides') ?? _showPageGuides;
    _holdToSnap = flag('holdToSnap') ?? _holdToSnap;
    _stylusDetected = flag('stylusDetected') ?? _stylusDetected;
    _stylusOnly = flag('stylusOnly') ?? _stylusOnly;
  }

  /// A saved ARGB colour; `null` when it is not one, or is fully transparent (invisible ink).
  static Color? _color(Object? v) => v is int && v >= 0x01000000 && v <= 0xFFFFFFFF ? Color(v) : null;

  /// A saved width, kept within [tool]'s slider range.
  static double? _width(EditorTool tool, Object? v) {
    if (v is! num || !v.isFinite) return null;
    final range = widthRangeFor(tool);
    return v.toDouble().clamp(range.min, range.max);
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    super.dispose();
  }
}

/// Where [EditorPreferences] are kept.
abstract interface class PreferencesStore {
  /// The saved settings, `null` when there are none yet. May throw when they are damaged.
  Future<Map<String, Object?>?> read();

  Future<void> write(Map<String, Object?> json);
}

/// `settings.json` in the app's support directory (on Windows under `%APPDATA%`), next to
/// the Google session and away from the notebook library (`Documents\EasyNotes`): device
/// settings are never backed up to, or restored from, Google Drive. Written atomically
/// (a temporary file renamed over the old one), so a crash mid-write never leaves half a
/// file behind.
class FilePreferencesStore implements PreferencesStore {
  FilePreferencesStore(this.file);

  final File file;

  static const String fileName = 'settings.json';

  static Future<FilePreferencesStore> standard() async {
    final dir = await getApplicationSupportDirectory();
    return FilePreferencesStore(File('${dir.path}${Platform.pathSeparator}$fileName'));
  }

  @override
  Future<Map<String, Object?>?> read() async {
    if (!await file.exists()) return null;
    final json = jsonDecode(await file.readAsString());
    if (json is! Map) throw FormatException('not a JSON object', file.path);
    return json.cast<String, Object?>();
  }

  @override
  Future<void> write(Map<String, Object?> json) async {
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(const JsonEncoder.withIndent('  ').convert(json), flush: true);
    await tmp.rename(file.path);
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdfrx/pdfrx.dart';

void main() => runApp(const PdfNotesApp());

class PdfNotesApp extends StatelessWidget {
  const PdfNotesApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'PDF Notes',
      theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
      home: const ReaderPage(),
    );
  }
}

// ---------------------------------------------------------------------------
// INK (pen) data and logic
// ---------------------------------------------------------------------------

enum InkTool { scroll, pen, highlighter, eraser }

class InkStroke {
  InkStroke(this.color, this.width, this.highlighter, [List<Offset>? pts])
      : points = pts ?? <Offset>[];

  final int color; // 0xAARRGGBB
  final double width; // fraction of page width
  final bool highlighter;
  final List<Offset> points; // normalised 0..1 inside the page

  Map<String, dynamic> toJson() => {
        'c': color,
        'w': width,
        'h': highlighter,
        'p': [
          for (final o in points) ...[o.dx, o.dy]
        ],
      };

  factory InkStroke.fromJson(Map<String, dynamic> j) {
    final raw = (j['p'] as List).cast<num>();
    final pts = <Offset>[];
    for (int i = 0; i + 1 < raw.length; i += 2) {
      pts.add(Offset(raw[i].toDouble(), raw[i + 1].toDouble()));
    }
    return InkStroke(
      (j['c'] as num).toInt(),
      (j['w'] as num).toDouble(),
      j['h'] as bool,
      pts,
    );
  }
}

class _InkAction {
  _InkAction(this.added, this.page, this.strokes);
  final bool added; // true = strokes were added, false = strokes were erased
  final int page;
  final List<InkStroke> strokes;
}

int _fnv(String s) {
  int h = 0x811c9dc5;
  for (final u in s.codeUnits) {
    h ^= u;
    h = (h * 0x01000193) & 0xFFFFFFFF;
  }
  return h;
}

class InkModel extends ChangeNotifier {
  final Map<int, List<InkStroke>> _strokes = {};
  final List<_InkAction> _history = [];
  final ValueNotifier<bool> drawing = ValueNotifier<bool>(false);

  InkTool _tool = InkTool.scroll;
  InkTool _activeTool = InkTool.scroll;
  int penColor = 0xFF000000;
  int highlighterColor = 0xFFFBC02D;
  double penWidth = 3;
  double highlighterWidth = 18;
  double eraserRadius = 16;
  bool invertInk = false;

  File? _file;
  Timer? _timer;
  int? _activePointer;
  int _page = 0;
  InkStroke? _current;
  List<InkStroke> _erased = [];

  InkTool get tool => _tool;
  bool get isDrawing => _tool != InkTool.scroll;

  int get color => _tool == InkTool.highlighter ? highlighterColor : penColor;
  set color(int v) {
    if (_tool == InkTool.highlighter) {
      highlighterColor = v;
    } else {
      penColor = v;
    }
    notifyListeners();
  }

  double get width {
    switch (_tool) {
      case InkTool.highlighter:
        return highlighterWidth;
      case InkTool.eraser:
        return eraserRadius;
      default:
        return penWidth;
    }
  }

  set width(double v) {
    switch (_tool) {
      case InkTool.highlighter:
        highlighterWidth = v;
        break;
      case InkTool.eraser:
        eraserRadius = v;
        break;
      default:
        penWidth = v;
    }
    notifyListeners();
  }

  bool get canUndo => _history.isNotEmpty;

  List<InkStroke> strokesOf(int page) => _strokes[page] ?? const [];

  void setTool(InkTool t) {
    _tool = t;
    drawing.value = t != InkTool.scroll;
    notifyListeners();
  }

  void setInvert(bool v) {
    invertInk = v;
    notifyListeners();
  }

  // ----- load / save -----

  Future<void> attach(String pdfPath) async {
    _strokes.clear();
    _history.clear();
    final len = await File(pdfPath).length();
    final name = pdfPath.split('/').last;
    final dir = await getApplicationDocumentsDirectory();
    final key = _fnv('$name:$len').toRadixString(16);
    final f = File('${dir.path}/ink_$key.json');
    _file = f;
    if (await f.exists()) {
      try {
        final data = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
        final pages = data['pages'] as Map<String, dynamic>;
        for (final e in pages.entries) {
          _strokes[int.parse(e.key)] = [
            for (final s in (e.value as List))
              InkStroke.fromJson(s as Map<String, dynamic>)
          ];
        }
      } catch (_) {}
    }
    notifyListeners();
  }

  void _scheduleSave() {
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 400), _saveNow);
  }

  Future<void> _saveNow() async {
    final f = _file;
    if (f == null) return;
    final data = {
      'pages': {
        for (final e in _strokes.entries)
          if (e.value.isNotEmpty)
            '${e.key}': [for (final s in e.value) s.toJson()]
      }
    };
    try {
      await f.writeAsString(jsonEncode(data));
    } catch (_) {}
  }

  // ----- pointer handling -----

  void down(int id, int page, Offset pos, Size size) {
    if (_activePointer != null || _tool == InkTool.scroll) return;
    _activePointer = id;
    _activeTool = _tool;
    _page = page;
    if (_tool == InkTool.eraser) {
      _erased = [];
      _eraseAt(page, pos, size);
    } else {
      final hl = _tool == InkTool.highlighter;
      final px = hl ? highlighterWidth : penWidth;
      final s = InkStroke(
        hl ? highlighterColor : penColor,
        px / size.width,
        hl,
        [Offset(pos.dx / size.width, pos.dy / size.height)],
      );
      _current = s;
      (_strokes[page] ??= []).add(s);
    }
    notifyListeners();
  }

  void move(int id, Offset pos, Size size) {
    if (id != _activePointer) return;
    if (_activeTool == InkTool.eraser) {
      _eraseAt(_page, pos, size);
    } else {
      final c = _current;
      if (c == null) return;
      final p = Offset(pos.dx / size.width, pos.dy / size.height);
      if ((p - c.points.last).distance * size.width < 0.8) return;
      c.points.add(p);
    }
    notifyListeners();
  }

  void up(int id) {
    if (id != _activePointer) return;
    _activePointer = null;
    if (_activeTool == InkTool.eraser) {
      if (_erased.isNotEmpty) {
        _history.add(_InkAction(false, _page, _erased));
        _scheduleSave();
      }
      _erased = [];
    } else if (_current != null) {
      _history.add(_InkAction(true, _page, [_current!]));
      _current = null;
      _scheduleSave();
    }
    notifyListeners();
  }

  void undo() {
    if (_history.isEmpty || _activePointer != null) return;
    final a = _history.removeLast();
    final list = (_strokes[a.page] ??= []);
    if (a.added) {
      for (final s in a.strokes) {
        list.remove(s);
      }
    } else {
      list.addAll(a.strokes);
    }
    _scheduleSave();
    notifyListeners();
  }

  // ----- erasing -----

  void _eraseAt(int page, Offset pos, Size size) {
    final list = _strokes[page];
    if (list == null) return;
    list.removeWhere((s) {
      final r = eraserRadius + s.width * size.width / 2;
      final hit = _hits(s, pos, size, r);
      if (hit) _erased.add(s);
      return hit;
    });
  }

  bool _hits(InkStroke s, Offset pos, Size size, double r) {
    Offset px(Offset n) => Offset(n.dx * size.width, n.dy * size.height);
    final pts = s.points;
    if (pts.length == 1) return (px(pts[0]) - pos).distance <= r;
    for (int i = 1; i < pts.length; i++) {
      if (_segDist(pos, px(pts[i - 1]), px(pts[i])) <= r) return true;
    }
    return false;
  }

  double _segDist(Offset p, Offset a, Offset b) {
    final ab = b - a;
    final l2 = ab.dx * ab.dx + ab.dy * ab.dy;
    if (l2 == 0) return (p - a).distance;
    final ap = p - a;
    final t = ((ap.dx * ab.dx + ap.dy * ab.dy) / l2).clamp(0.0, 1.0).toDouble();
    final proj = Offset(a.dx + ab.dx * t, a.dy + ab.dy * t);
    return (p - proj).distance;
  }

  @override
  void dispose() {
    _timer?.cancel();
    drawing.dispose();
    super.dispose();
  }
}

class InkPainter extends CustomPainter {
  InkPainter(this.strokes, this.invert);
  final List<InkStroke> strokes;
  final bool invert;

  @override
  void paint(Canvas canvas, Size size) {
    for (final s in strokes) {
      int c = s.color;
      if (invert) c = (c & 0xFF000000) | (~c & 0x00FFFFFF);
      if (s.highlighter) c = (0x59 << 24) | (c & 0x00FFFFFF);
      final w = math.max(s.width * size.width, 0.5);
      final paint = Paint()
        ..color = Color(c)
        ..style = PaintingStyle.stroke
        ..strokeWidth = w
        ..strokeCap = s.highlighter ? StrokeCap.butt : StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..isAntiAlias = true;
      final pts = [
        for (final p in s.points) Offset(p.dx * size.width, p.dy * size.height)
      ];
      if (pts.length == 1) {
        paint.style = PaintingStyle.fill;
        canvas.drawCircle(pts[0], w / 2, paint);
        continue;
      }
      final path = Path()..moveTo(pts[0].dx, pts[0].dy);
      for (int i = 1; i < pts.length - 1; i++) {
        final mx = (pts[i].dx + pts[i + 1].dx) / 2;
        final my = (pts[i].dy + pts[i + 1].dy) / 2;
        path.quadraticBezierTo(pts[i].dx, pts[i].dy, mx, my);
      }
      path.lineTo(pts.last.dx, pts.last.dy);
      canvas.drawPath(path, paint);
    }
  }

  @override
  bool shouldRepaint(covariant InkPainter oldDelegate) => true;
}

/// Sits on top of one PDF page: draws saved strokes and catches pen input.
class PageInk extends StatelessWidget {
  const PageInk({super.key, required this.model, required this.page});
  final InkModel model;
  final int page;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: model,
      builder: (context, _) {
        return LayoutBuilder(
          builder: (context, constraints) {
            final size = constraints.biggest;
            final canvas = CustomPaint(
              size: size,
              painter: InkPainter(
                List<InkStroke>.of(model.strokesOf(page)),
                model.invertInk,
              ),
            );
            if (!model.isDrawing) return IgnorePointer(child: canvas);
            return Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: (e) =>
                  model.down(e.pointer, page, e.localPosition, size),
              onPointerMove: (e) => model.move(e.pointer, e.localPosition, size),
              onPointerUp: (e) => model.up(e.pointer),
              onPointerCancel: (e) => model.up(e.pointer),
              child: canvas,
            );
          },
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// Toolbar
// ---------------------------------------------------------------------------

const List<int> _palette = [
  0xFF000000, 0xFF616161, 0xFFFFFFFF, 0xFFD32F2F, 0xFFF57C00, 0xFFFBC02D,
  0xFF8BC34A, 0xFF388E3C, 0xFF00897B, 0xFF00BCD4, 0xFF1976D2, 0xFF303F9F,
  0xFF7B1FA2, 0xFFE91E63, 0xFF5D4037, 0xFFFF80AB,
];

class InkToolbar extends StatelessWidget {
  const InkToolbar({super.key, required this.model});
  final InkModel model;

  Future<void> _pickColor(BuildContext context) async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) {
          final c = model.color;
          int r = (c >> 16) & 0xFF, g = (c >> 8) & 0xFF, b = c & 0xFF;
          void setRgb(int nr, int ng, int nb) {
            model.color = 0xFF000000 | (nr << 16) | (ng << 8) | nb;
            setLocal(() {});
          }

          Widget slider(String label, int v, ValueChanged<double> f) => Row(
                children: [
                  SizedBox(width: 20, child: Text(label)),
                  Expanded(
                    child: Slider(
                      value: v.toDouble(),
                      min: 0,
                      max: 255,
                      onChanged: f,
                    ),
                  ),
                ],
              );

          return AlertDialog(
            title: const Text('Ink colour'),
            content: SizedBox(
              width: 320,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final p in _palette)
                        GestureDetector(
                          onTap: () {
                            model.color = p;
                            setLocal(() {});
                          },
                          child: Container(
                            width: 36,
                            height: 36,
                            decoration: BoxDecoration(
                              color: Color(p),
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: p == model.color
                                    ? Colors.indigo
                                    : Colors.grey,
                                width: p == model.color ? 3 : 1,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Container(height: 28, color: Color(model.color)),
                  slider('R', r, (v) => setRgb(v.toInt(), g, b)),
                  slider('G', g, (v) => setRgb(r, v.toInt(), b)),
                  slider('B', b, (v) => setRgb(r, g, v.toInt())),
                ],
              ),
            ),
            actions: [
              FilledButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Done'),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _toolButton(InkTool t, IconData icon, String tip) {
    final selected = model.tool == t;
    return IconButton(
      tooltip: tip,
      isSelected: selected,
      icon: Icon(icon),
      style: selected
          ? IconButton.styleFrom(
              backgroundColor: Colors.indigo.withAlpha(40),
            )
          : null,
      onPressed: () => model.setTool(t),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: model,
      builder: (context, _) {
        final t = model.tool;
        double min = 1, max = 12;
        if (t == InkTool.highlighter) {
          min = 8;
          max = 40;
        } else if (t == InkTool.eraser) {
          min = 6;
          max = 40;
        }
        return Material(
          elevation: 4,
          child: SafeArea(
            top: false,
            child: SizedBox(
              height: 60,
              child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  const SizedBox(width: 8),
                  _toolButton(InkTool.scroll, Icons.pan_tool_alt, 'Scroll / zoom'),
                  _toolButton(InkTool.pen, Icons.edit, 'Pen'),
                  _toolButton(InkTool.highlighter, Icons.highlight, 'Highlighter'),
                  _toolButton(InkTool.eraser, Icons.auto_fix_normal, 'Eraser'),
                  IconButton(
                    tooltip: 'Undo',
                    icon: const Icon(Icons.undo),
                    onPressed: model.canUndo ? model.undo : null,
                  ),
                  if (t == InkTool.pen || t == InkTool.highlighter)
                    GestureDetector(
                      onTap: () => _pickColor(context),
                      child: Container(
                        width: 34,
                        height: 34,
                        margin: const EdgeInsets.symmetric(horizontal: 8),
                        decoration: BoxDecoration(
                          color: Color(model.color),
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.grey, width: 2),
                        ),
                      ),
                    ),
                  if (t != InkTool.scroll)
                    SizedBox(
                      width: 200,
                      child: Slider(
                        value: model.width.clamp(min, max).toDouble(),
                        min: min,
                        max: max,
                        onChanged: (v) => model.width = v,
                      ),
                    ),
                  const SizedBox(width: 8),
                ],
              ),
            ),
            ),
          ),
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// Reader screen (page colours + ink)
// ---------------------------------------------------------------------------

class PageTheme {
  final String name;
  final ColorFilter? filter;
  const PageTheme(this.name, this.filter);
}

const List<double> _invert = <double>[
  -1, 0, 0, 0, 255,
  0, -1, 0, 0, 255,
  0, 0, -1, 0, 255,
  0, 0, 0, 1, 0,
];

class ReaderPage extends StatefulWidget {
  const ReaderPage({super.key});

  @override
  State<ReaderPage> createState() => _ReaderPageState();
}

class _ReaderPageState extends State<ReaderPage> {
  final InkModel _ink = InkModel();
  String? _path;
  String _fileName = 'PDF Notes';
  int _themeIndex = 0;
  Color _custom = const Color(0xFFE8F5E9);

  @override
  void dispose() {
    _ink.dispose();
    super.dispose();
  }

  List<PageTheme> get _themes => [
        const PageTheme('Normal', null),
        const PageTheme(
            'Sepia', ColorFilter.mode(Color(0xFFF1E0B8), BlendMode.multiply)),
        const PageTheme('Night', ColorFilter.matrix(_invert)),
        const PageTheme('Soft green',
            ColorFilter.mode(Color(0xFFD9EDD3), BlendMode.multiply)),
        const PageTheme('Light blue',
            ColorFilter.mode(Color(0xFFD6E6F5), BlendMode.multiply)),
        PageTheme('Custom', ColorFilter.mode(_custom, BlendMode.multiply)),
      ];

  Future<void> _openPdf() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['pdf'],
    );
    final path = result?.files.single.path;
    if (path != null) {
      final name = result!.files.single.name;
      await _ink.attach(path);
      _ink.setTool(InkTool.scroll);
      setState(() {
        _path = path;
        _fileName = name;
      });
    }
  }

  void _setTheme(int i) {
    setState(() => _themeIndex = i);
    _ink.setInvert(i == 2);
  }

  Future<void> _pickCustomColor() async {
    double r = _custom.red.toDouble();
    double g = _custom.green.toDouble();
    double b = _custom.blue.toDouble();
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) {
          final c = Color.fromARGB(255, r.toInt(), g.toInt(), b.toInt());
          Widget slider(String label, double v, ValueChanged<double> f) =>
              Row(children: [
                SizedBox(width: 20, child: Text(label)),
                Expanded(
                    child: Slider(value: v, min: 0, max: 255, onChanged: f)),
              ]);
          return AlertDialog(
            title: const Text('Custom page colour'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(height: 50, color: c),
                slider('R', r, (v) => setLocal(() => r = v)),
                slider('G', g, (v) => setLocal(() => g = v)),
                slider('B', b, (v) => setLocal(() => b = v)),
              ],
            ),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('Cancel')),
              FilledButton(
                onPressed: () {
                  setState(() => _custom = c);
                  _setTheme(5);
                  Navigator.pop(ctx);
                },
                child: const Text('Apply'),
              ),
            ],
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final themes = _themes;
    return Scaffold(
      appBar: AppBar(
        title: Text(_fileName, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: 'Open PDF',
            icon: const Icon(Icons.folder_open),
            onPressed: _openPdf,
          ),
          PopupMenuButton<int>(
            tooltip: 'Page colour',
            icon: const Icon(Icons.palette),
            onSelected: (i) {
              if (i == 5) {
                _pickCustomColor();
              } else {
                _setTheme(i);
              }
            },
            itemBuilder: (_) => [
              for (int i = 0; i < themes.length; i++)
                CheckedPopupMenuItem<int>(
                  value: i,
                  checked: i == _themeIndex,
                  child: Text(themes[i].name),
                ),
            ],
          ),
        ],
      ),
      body: _path == null
          ? Center(
              child: FilledButton.icon(
                onPressed: _openPdf,
                icon: const Icon(Icons.folder_open),
                label: const Text('Open a PDF'),
              ),
            )
          : Container(
              color: _themeIndex == 2 ? Colors.black : Colors.grey.shade300,
              child: ColorFiltered(
                colorFilter: themes[_themeIndex].filter ??
                    const ColorFilter.mode(Colors.transparent, BlendMode.dst),
                child: ValueListenableBuilder<bool>(
                  valueListenable: _ink.drawing,
                  builder: (context, drawing, _) => PdfViewer.file(
                    _path!,
                    key: ValueKey(_path),
                    params: PdfViewerParams(
                      panEnabled: !drawing,
                      scaleEnabled: !drawing,
                      pageOverlaysBuilder: (context, pageRect, page) => [
                        Positioned.fill(
                          child: PageInk(model: _ink, page: page.pageNumber),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
      bottomNavigationBar: _path == null ? null : InkToolbar(model: _ink),
    );
  }
}

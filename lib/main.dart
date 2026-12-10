import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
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

class PageTheme {
  final String name;
  final ColorFilter? filter;
  const PageTheme(this.name, this.filter);
}

// Colour matrix that inverts colours (night mode).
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
  String? _path;
  String _fileName = 'PDF Notes';
  int _themeIndex = 0;
  Color _custom = const Color(0xFFE8F5E9);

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
      setState(() {
        _path = path;
        _fileName = result!.files.single.name;
      });
    }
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
                  setState(() {
                    _custom = c;
                    _themeIndex = 5;
                  });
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
                setState(() => _themeIndex = i);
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
                    const ColorFilter.mode(
                        Colors.transparent, BlendMode.dst),
                child: PdfViewer.file(_path!, key: ValueKey(_path)),
              ),
            ),
    );
  }
}

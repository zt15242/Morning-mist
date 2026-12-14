import 'dart:async';
import 'dart:math' as math;

import 'package:bao_agent/office.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart';
import 'package:two_dimensional_scrollables/two_dimensional_scrollables.dart';

import '../l10n/l10n.dart';
import '../platform/app_platform.dart';
import '../theme/workbench_theme.dart' show themeColors;
import 'file_service.dart';
import 'ide_button.dart';

/// One read-only pane for the chat and workbench. A remote path is never
/// passed to the local platform viewer.
class IdeDocumentPreview extends StatefulWidget {
  const IdeDocumentPreview({
    super.key,
    required this.path,
    required this.files,
    this.read,
    this.onOpenInDefaultApp,
  });

  final String path;
  final IdeFileService files;
  final Future<Uint8List> Function(String)? read;
  final VoidCallback? onOpenInDefaultApp;

  @override
  State<IdeDocumentPreview> createState() => _DocumentState();
}

OfficeContent _parse((OfficeKind, Uint8List) input) =>
    OfficeContent.parse(input.$1, input.$2, images: true);

class _DocumentState extends State<IdeDocumentPreview> {
  bool get _local => widget.files is! IdeHostFiles;
  bool get _pdf => p.extension(widget.path).toLowerCase() == '.pdf';
  OfficeKind? get _kind => officeKind(widget.path);
  bool get _quickLook => !_pdf && _local && AppPlatform.isMacOSApp;
  late bool _native = _quickLook && _kind != OfficeKind.workbook;
  Future<Object>? _loading;
  int _revision = 0;

  void _refresh() => setState(() {
    _loading = null;
    _revision++;
  });

  @override
  void didUpdateWidget(IdeDocumentPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path || oldWidget.files != widget.files) {
      _native = _quickLook && _kind != OfficeKind.workbook;
      _loading = null;
      _revision++;
    }
  }

  Future<Object> _load() async {
    final path = widget.path;
    final files = widget.files;
    final read = widget.read;
    final kind = _kind;
    final limit = kind == null ? 128 * 1024 * 1024 : OfficeContent.maxBytes;
    final size = await byteSizeThrough(files, path);
    if (size != null && size > limit) throw const OfficeTooLarge();
    final bytes = await (read != null
        ? read(path)
        : readBytesThrough(files, path));
    if (bytes.length > limit) throw const OfficeTooLarge();
    if (kind == null) return bytes;
    return compute(_parse, (kind, bytes));
  }

  Widget _error(String text) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(18),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.description_outlined, size: 36),
          const SizedBox(height: 12),
          Text(text, textAlign: TextAlign.center),
          const SizedBox(height: 12),
          IdeButton(label: context.l10n.healthRetry, onPressed: _refresh),
        ],
      ),
    ),
  );

  Widget _body(BuildContext context) {
    final l = context.l10n;
    if (_native) {
      return AppKitView(
        viewType: 'baocode/office-quick-look',
        creationParams: widget.path,
        creationParamsCodec: const StandardMessageCodec(),
      );
    }
    if (!_pdf && _kind == null) return _error(l.documentPreviewLegacy);
    Widget pdf(Uint8List? bytes) => _PdfPane(
      path: widget.path,
      bytes: bytes,
      error: () => _error(l.documentPreviewFailed),
    );
    // PDFium can seek directly on disk. Only remote PDFs need a byte buffer.
    if (_pdf &&
        _local &&
        (widget.read == null || widget.read == readFileBytes)) {
      return pdf(null);
    }
    return FutureBuilder<Object>(
      future: _loading ??= _load(),
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return _error(
            snapshot.error is OfficeTooLarge
                ? l.documentPreviewTooLarge
                : l.documentPreviewFailed,
          );
        }
        if (snapshot.data case final OfficeContent content) {
          return _OfficePane(content);
        }
        if (snapshot.data case final Uint8List bytes) return pdf(bytes);
        return const Center(child: CircularProgressIndicator.adaptive());
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Material(
      color: themeColors['editor.background'],
      textStyle: TextStyle(
        fontSize: 13,
        color: themeColors['editor.foreground'],
      ),
      child: Column(
        children: [
          _Bar([
            Text(
              p.extension(widget.path).substring(1).toUpperCase(),
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            if (_quickLook && _kind != null) ...[
              const SizedBox(width: 12),
              for (final native in [false, true])
                IdeButton(
                  label: native
                      ? l.documentPreviewQuickLook
                      : l.documentPreviewContent,
                  secondary: native != _native,
                  onPressed: () => setState(() => _native = native),
                ),
            ],
            _button(Icons.refresh, l.commonRefresh, _refresh),
            if (widget.onOpenInDefaultApp case final open?)
              _button(Icons.open_in_new, l.openInDefaultApp, open),
          ]),
          Expanded(
            child: KeyedSubtree(
              key: ValueKey(_revision),
              child: _body(context),
            ),
          ),
        ],
      ),
    );
  }
}

class _Bar extends StatelessWidget {
  const _Bar(this.children);
  final List<Widget> children;
  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    decoration: BoxDecoration(
      border: Border(bottom: BorderSide(color: Theme.of(context).dividerColor)),
    ),
    child: SingleChildScrollView(
      primary: false,
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
      child: Row(children: children),
    ),
  );
}

Widget _button(IconData icon, String label, VoidCallback? run) => IconButton(
  tooltip: label,
  icon: Icon(icon, size: 16),
  onPressed: run,
  padding: EdgeInsets.zero,
  constraints: const BoxConstraints.tightFor(width: 30, height: 28),
  visualDensity: VisualDensity.compact,
);

Widget _search(String label, ValueChanged<String> changed) => SizedBox(
  width: 162,
  height: 28,
  child: TextField(
    style: const TextStyle(fontSize: 12),
    decoration: InputDecoration(
      isDense: true,
      hintText: label,
      prefixIcon: const Icon(Icons.search, size: 15),
      prefixIconConstraints: const BoxConstraints.tightFor(width: 25),
      contentPadding: const EdgeInsets.symmetric(vertical: 7),
      border: const OutlineInputBorder(),
    ),
    onChanged: changed,
  ),
);

class _OfficePane extends StatefulWidget {
  const _OfficePane(this.content);
  final OfficeContent content;
  @override
  State<_OfficePane> createState() => _OfficeState();
}

class _OfficeState extends State<_OfficePane> {
  int _section = 0;
  String _filter = '';
  double _zoom = 1;
  Timer? _debounce;
  Timer? _copyFeedback;

  Future<void> _copy(List<OfficeRow> rows) async {
    final text = rows
        .where((row) => row.image == null)
        .map((row) => row.text)
        .join('\n');
    if (text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    _copyFeedback?.cancel();
    setState(() {
      _copyFeedback = Timer(
        const Duration(seconds: 2),
        () => setState(() => _copyFeedback = null),
      );
    });
  }

  OfficeKind get kind => widget.content.kind;

  @override
  void dispose() {
    _debounce?.cancel();
    _copyFeedback?.cancel();
    super.dispose();
  }

  void _select(int index) {
    _debounce?.cancel();
    _copyFeedback?.cancel();
    setState(() {
      _copyFeedback = null;
      _section = index;
      _filter = '';
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final sections = widget.content.sections;
    final current = sections[_section];
    final rows = _filter.isEmpty
        ? current.rows
        : current.rows
              .where(
                (row) => row.cells.values.any(
                  (s) => s.toLowerCase().contains(_filter),
                ),
              )
              .toList();
    final workbook = kind == OfficeKind.workbook;
    final slides = kind == OfficeKind.presentation;
    return Column(
      children: [
        _Bar([
          if (slides) ...[
            _button(
              Icons.chevron_left,
              l.documentPreviewPrevious,
              _section == 0 ? null : () => _select(_section - 1),
            ),
            Text('${_section + 1} / ${sections.length}'),
            _button(
              Icons.chevron_right,
              l.documentPreviewNext,
              _section + 1 == sections.length
                  ? null
                  : () => _select(_section + 1),
            ),
          ],
          KeyedSubtree(
            key: ValueKey(_section),
            child: _search(l.documentPreviewFilter, (text) {
              _debounce?.cancel();
              _debounce = Timer(
                const Duration(milliseconds: 150),
                () => setState(() => _filter = text.trim().toLowerCase()),
              );
            }),
          ),
          _button(
            _copyFeedback == null ? Icons.copy : Icons.check,
            _copyFeedback == null ? l.documentPreviewCopy : l.turnCopied,
            rows.any((r) => r.cells.isNotEmpty) ? () => _copy(rows) : null,
          ),
          if (_filter.isNotEmpty)
            Text('  ${rows.length} / ${current.rows.length}'),
          _button(
            Icons.remove,
            l.cmdZoomOut,
            _zoom <= .75 ? null : () => setState(() => _zoom -= .25),
          ),
          Text('${(_zoom * 100).round()}%'),
          _button(
            Icons.add,
            l.cmdZoomIn,
            _zoom >= 2 ? null : () => setState(() => _zoom += .25),
          ),
        ]),
        Expanded(
          child: KeyedSubtree(
            key: ValueKey((_section, _filter)),
            child: rows.isEmpty
                ? Center(
                    child: Text(
                      _filter.isEmpty
                          ? l.documentPreviewEmpty
                          : l.documentPreviewNoMatches,
                    ),
                  )
                : workbook
                ? _Sheet(rows, _zoom)
                : _ReadingView(rows, _zoom, slides),
          ),
        ),
        if (workbook)
          Row(
            children: [
              PopupMenuButton<int>(
                tooltip: l.documentPreviewSheets,
                icon: const Icon(Icons.list, size: 17),
                initialValue: _section,
                onSelected: _select,
                itemBuilder: (_) => [
                  for (var i = 0; i < sections.length; i++)
                    PopupMenuItem(value: i, child: Text(sections[i].name)),
                ],
              ),
              Expanded(
                child: _Bar([
                  for (var i = 0; i < sections.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(right: 4),
                      child: IdeButton(
                        label: sections[i].name,
                        secondary: i != _section,
                        onPressed: () => _select(i),
                      ),
                    ),
                ]),
              ),
            ],
          ),
      ],
    );
  }
}

class _Sheet extends StatelessWidget {
  const _Sheet(this.rows, this.zoom);
  final List<OfficeRow> rows;
  final double zoom;

  @override
  Widget build(BuildContext context) {
    final last = rows.fold<int>(
      0,
      (last, row) => math.max(last, row.cells.keys.reduce(math.max)),
    );
    final line = BorderSide(color: Theme.of(context).dividerColor, width: .5);
    final header = themeColors['editor.foreground'].withValues(alpha: .065);
    return SelectionArea(
      child: TableView.builder(
        diagonalDragBehavior: DiagonalDragBehavior.free,
        pinnedRowCount: 1,
        pinnedColumnCount: 1,
        rowCount: rows.length + 1,
        columnCount: last + 2,
        columnBuilder: (i) => TableSpan(
          extent: FixedTableSpanExtent(i == 0 ? 62 * zoom : 174 * zoom),
        ),
        rowBuilder: (i) =>
            TableSpan(extent: FixedTableSpanExtent((i == 0 ? 26 : 33) * zoom)),
        cellBuilder: (context, pos) {
          final x = pos.column - 1, y = pos.row - 1;
          final heading = x < 0 || y < 0;
          final value = y < 0
              ? (x < 0 ? '' : officeColumn(x))
              : x < 0
              ? '${rows[y].number}'
              : rows[y].cells[x] ?? '';
          final text = Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: (heading ? 11 : 13) * zoom,
              fontWeight: heading ? FontWeight.w600 : null,
            ),
          );
          return TableViewCell(
            child: Container(
              alignment: heading ? Alignment.center : Alignment.centerLeft,
              padding: const EdgeInsets.symmetric(horizontal: 7),
              decoration: BoxDecoration(
                color: heading ? header : null,
                border: Border(right: line, bottom: line),
              ),
              child: !heading && value.isNotEmpty
                  ? Tooltip(message: value, child: text)
                  : text,
            ),
          );
        },
      ),
    );
  }
}

class _ReadingView extends StatelessWidget {
  const _ReadingView(this.rows, this.zoom, this.slides);
  final List<OfficeRow> rows;
  final double zoom;
  final bool slides;
  @override
  Widget build(BuildContext context) => SelectionArea(
    child: ListView.builder(
      primary: false,
      padding: const EdgeInsets.all(20),
      itemCount: rows.length,
      itemBuilder: (context, i) {
        final row = rows[i];
        if (row.image case final bytes?) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Image.memory(
              bytes,
              fit: BoxFit.contain,
              cacheWidth: 1200,
              errorBuilder: (_, _, _) =>
                  const Icon(Icons.broken_image_outlined),
            ),
          );
        }
        if (row.cells.length > 1) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final cell in row.cells.values)
                Expanded(
                  child: Container(
                    decoration: BoxDecoration(
                      border: Border.all(
                        color: Theme.of(context).dividerColor,
                        width: .5,
                      ),
                    ),
                    padding: const EdgeInsets.all(6),
                    child: Text(cell, style: TextStyle(fontSize: 13 * zoom)),
                  ),
                ),
            ],
          );
        }
        return Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Text(
            row.text,
            style: TextStyle(
              height: 1.55,
              fontSize:
                  (row.heading
                      ? 21
                      : slides
                      ? 16
                      : 14) *
                  zoom,
              fontWeight: row.heading ? FontWeight.w600 : null,
            ),
          ),
        );
      },
    ),
  );
}

class _PdfPane extends StatefulWidget {
  const _PdfPane({
    required this.path,
    required this.bytes,
    required this.error,
  });
  final String path;
  final Uint8List? bytes;
  final Widget Function() error;
  @override
  State<_PdfPane> createState() => _PdfState();
}

class _PdfState extends State<_PdfPane> {
  final _controller = PdfViewerController();
  late final _finder = PdfTextSearchSession(_controller);
  int _page = 1, _count = 0;
  // A refresh must not reuse the document cached for a previous revision,
  // even if another tab still holds that file.
  late final _source = PdfDocumentRefKey(widget.path, [Object()]);
  late final PdfDocumentRef _document = widget.bytes == null
      ? PdfDocumentRefFile(widget.path, key: _source)
      : PdfDocumentRefData(
          widget.bytes!,
          sourceName: widget.path,
          key: _source,
        );
  @override
  void dispose() {
    _finder.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final params = PdfViewerParams(
      backgroundColor: themeColors['editor.background'],
      pagePaintCallbacks: [_finder.pageTextMatchPaintCallback],
      onViewerReady: (document, _) {
        if (mounted) setState(() => _count = document.pages.length);
      },
      onPageChanged: (page) {
        if (mounted && page != null) setState(() => _page = page);
      },
      errorBannerBuilder: (_, _, _, _) => widget.error(),
    );
    return Column(
      children: [
        if (_count > 0)
          _Bar([
            _button(
              Icons.chevron_left,
              l.documentPreviewPrevious,
              _page <= 1
                  ? null
                  : () => _controller.goToPage(pageNumber: _page - 1),
            ),
            Text('$_page / $_count'),
            _button(
              Icons.chevron_right,
              l.documentPreviewNext,
              _page >= _count
                  ? null
                  : () => _controller.goToPage(pageNumber: _page + 1),
            ),
            _button(Icons.remove, l.cmdZoomOut, _controller.zoomDown),
            _button(Icons.add, l.cmdZoomIn, _controller.zoomUp),
            _search(l.searchTitle, _finder.startTextSearch),
            ListenableBuilder(
              listenable: _finder,
              builder: (context, _) => Row(
                children: [
                  if (_finder.matches.isNotEmpty)
                    Text(
                      '  ${(_finder.currentIndex ?? -1) + 1} / ${_finder.matches.length}',
                    ),
                  _button(
                    Icons.expand_less,
                    l.cmdEditorPreviousMatchFindAction,
                    _finder.hasMatches ? _finder.goToPrevMatch : null,
                  ),
                  _button(
                    Icons.expand_more,
                    l.cmdEditorNextMatchFindAction,
                    _finder.hasMatches ? _finder.goToNextMatch : null,
                  ),
                ],
              ),
            ),
          ]),
        Expanded(
          child: PdfViewer(_document, controller: _controller, params: params),
        ),
      ],
    );
  }
}

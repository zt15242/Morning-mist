/// Read-only Office Open XML content shared by the desktop viewer and Read.
/// Only parts within the ZIP are read. No external links, macros or formulas
/// are executed, and no files are extracted to the filesystem.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

enum OfficeKind { workbook, document, presentation }

OfficeKind? officeKind(String path) =>
    switch (p.extension(path).toLowerCase()) {
      '.xlsx' || '.xlsm' => OfficeKind.workbook,
      '.docx' || '.docm' => OfficeKind.document,
      '.pptx' || '.pptm' || '.ppsx' => OfficeKind.presentation,
      _ => null,
    };

String officeColumn(int index) {
  var result = '';
  for (var n = index + 1; n > 0; n = (n - 1) ~/ 26) {
    result = String.fromCharCode(65 + (n - 1) % 26) + result;
  }
  return result;
}

class OfficeRow {
  const OfficeRow(this.cells, {this.number, this.heading = false, this.image});
  final Map<int, String> cells;
  final int? number;
  final bool heading;
  final Uint8List? image;

  String get text {
    if (number == null) return cells.values.join('\t');
    return cells.entries
        .map((e) => '${officeColumn(e.key)}$number=${e.value}')
        .join('\t');
  }
}

class OfficeSection {
  const OfficeSection(this.name, this.rows);
  final String name;
  final List<OfficeRow> rows;
}

class OfficeContent {
  const OfficeContent(this.kind, this.sections);
  final OfficeKind kind;
  final List<OfficeSection> sections;

  static const maxBytes = 64 * 1024 * 1024;

  Iterable<String> get lines sync* {
    for (final section in sections) {
      if (kind == OfficeKind.workbook) yield '[Sheet: ${section.name}]';
      if (kind == OfficeKind.presentation) yield '[Slide ${section.name}]';
      for (final row in section.rows) {
        yield* row.text.split('\n');
      }
    }
  }

  static OfficeContent parse(
    OfficeKind kind,
    Uint8List bytes, {
    bool images = false,
  }) {
    if (bytes.length > maxBytes) throw const OfficeTooLarge();
    final reader = _Parts(
      ZipDecoder().decodeBytes(bytes, throwOnError: true),
      images,
    );
    final sections = switch (kind) {
      OfficeKind.workbook => reader.workbook(),
      OfficeKind.document => [reader.page('word/document.xml', '')],
      OfficeKind.presentation => reader.slides(),
    };
    if (sections.isEmpty) throw const FormatException('No visible sections');
    return OfficeContent(kind, sections);
  }
}

class OfficeTooLarge implements Exception {
  const OfficeTooLarge();
}

extension on XmlElement {
  Iterable<XmlElement> all(String name) =>
      findAllElements(name, namespaceUri: '*');
  String? attr(String name) => getAttribute(name, namespaceUri: '*');
  String get runs => all('t').map((e) => e.innerText).join();
}

class _Parts {
  _Parts(this.archive, this.images);
  final Archive archive;
  final bool images;
  int _remaining = 96 * 1024 * 1024;
  int _textBudget = 12 * 1024 * 1024;
  int _items = 0;

  void _count(String value) {
    _textBudget -= value.length;
    if (++_items > 250000 || _textBudget < 0) throw const OfficeTooLarge();
  }

  Uint8List _bytes(String path) {
    final file = archive.findFile(path);
    if (file == null || !file.isFile) throw FormatException('Missing $path');
    if (file.size < 0 ||
        file.size > 16 * 1024 * 1024 ||
        file.size > _remaining) {
      throw const OfficeTooLarge();
    }
    final data = file.content;
    _remaining -= data.length;
    if (_remaining < 0) throw const OfficeTooLarge();
    return data;
  }

  XmlElement _xml(String path) {
    final text = utf8.decode(_bytes(path));
    if (text.contains('<!DOCTYPE')) {
      throw const FormatException('Unexpected DTD');
    }
    return XmlDocument.parse(text).rootElement;
  }

  Map<String, String> _links(String part) {
    final folder = p.posix.dirname(part);
    final path = '$folder/_rels/${p.posix.basename(part)}.rels';
    if (archive.findFile(path) == null) return {};
    final links = <String, String>{};
    for (final link in _xml(path).all('Relationship')) {
      final id = link.attr('Id');
      final target = link.attr('Target');
      if (id == null ||
          target == null ||
          link.attr('TargetMode') == 'External') {
        continue;
      }
      final uri = Uri.tryParse(target);
      if (uri == null || uri.hasScheme || uri.hasAuthority) continue;
      final resolved = p.posix.normalize(
        p.posix.join('/$folder', Uri.decodeComponent(uri.path)),
      );
      links[id] = resolved.substring(1);
    }
    return links;
  }

  String _part(XmlElement entry, Map<String, String> links) {
    // p:sldId has both a numeric id and a relationship r:id.
    final ref = entry.attributes
        .where((a) => a.localName == 'id' && a.name.prefix != null)
        .firstOrNull;
    return links[ref?.value] ??
        (throw const FormatException('Missing relationship'));
  }

  List<OfficeSection> slides() {
    const part = 'ppt/presentation.xml';
    final links = _links(part);
    var index = 0;
    return [
      for (final slide in _xml(part).all('sldId'))
        page(_part(slide, links), '${++index}'),
    ];
  }

  OfficeSection page(String part, String name) {
    final root = _xml(part);
    final links = images ? _links(part) : const <String, String>{};
    final rows = <OfficeRow>[];
    String paragraph(XmlElement node) {
      final text = StringBuffer();
      for (final e in node.descendantElements) {
        switch (e.localName) {
          case 't':
            text.write(e.innerText);
          case 'br':
          case 'cr':
            text.writeln();
          case 'tab':
            text.write('\t');
        }
      }
      return text.toString();
    }

    for (final node in root.descendantElements) {
      if (node.localName == 'p') {
        if (node.ancestors.whereType<XmlElement>().any(
          (a) => a.localName == 'tc' || a.localName == 'p',
        )) {
          continue;
        }
        final text = paragraph(node);
        if (text.trim().isEmpty) continue;
        _count(text);
        final style =
            node.all('pStyle').firstOrNull?.attr('val')?.toLowerCase() ?? '';
        rows.add(
          OfficeRow(
            {0: text},
            heading:
                style.startsWith('heading') ||
                style == 'title' ||
                (name.isNotEmpty && rows.isEmpty),
          ),
        );
      } else if (node.localName == 'tr') {
        final cells = <int, String>{};
        for (final cell in node.childElements.where(
          (c) => c.localName == 'tc',
        )) {
          final value = cell.all('p').map(paragraph).join('\n');
          _count(value);
          cells[cells.length] = value;
        }
        if (cells.isNotEmpty) rows.add(OfficeRow(cells));
      } else if (node.localName == 'blip') {
        if (!images) {
          rows.add(const OfficeRow({0: '[Embedded image]'}));
          continue;
        }
        final path = links[node.attr('embed')];
        if (path != null &&
            archive.findFile(path) != null &&
            const {
              '.jpg',
              '.jpeg',
              '.png',
              '.gif',
              '.webp',
            }.contains(p.posix.extension(path).toLowerCase())) {
          rows.add(OfficeRow(const {}, image: _bytes(path)));
        }
      }
    }
    return OfficeSection(name, rows);
  }

  List<OfficeSection> workbook() {
    const part = 'xl/workbook.xml';
    final book = _xml(part);
    final links = _links(part);
    const strings = 'xl/sharedStrings.xml';
    final shared = archive.findFile(strings) == null
        ? const <String>[]
        : _xml(strings).all('si').map((e) => e.runs).toList();
    final date1904 = const {
      '1',
      'true',
    }.contains(book.all('workbookPr').firstOrNull?.attr('date1904'));
    final formats = _formats();
    final sheets = <OfficeSection>[];
    for (final sheet in book.all('sheet')) {
      if ((sheet.attr('state') ?? 'visible') != 'visible') continue;
      final path = _part(sheet, links);
      final rows = <OfficeRow>[];
      int number = 0;
      for (final row in _xml(path).all('row')) {
        number = int.tryParse(row.attr('r') ?? '') ?? number + 1;
        final cells = <int, String>{};
        var column = -1;
        for (final cell in row.childElements.where((c) => c.localName == 'c')) {
          final ref = cell.attr('r') ?? '';
          var n = 0;
          for (final char in ref.codeUnits) {
            if (char < 65 || char > 90) break;
            n = n * 26 + char - 64;
            if (n > 16384) throw const FormatException('Invalid column');
          }
          column = n == 0 ? column + 1 : n - 1;
          final raw = cell.all('v').firstOrNull?.innerText ?? '';
          final formula = cell.all('f').firstOrNull?.innerText;
          final style = int.tryParse(cell.attr('s') ?? '') ?? 0;
          final value = switch (cell.attr('t')) {
            'inlineStr' => cell.runs,
            's' => shared[int.parse(raw)],
            'b' => raw == '1' ? 'TRUE' : 'FALSE',
            _ when raw.isEmpty && formula != null => '=$formula',
            null || 'n' => _format(raw, formats[style], date1904),
            _ => raw,
          };
          if (value.isEmpty) continue;
          _count(value);
          cells[column] = value;
        }
        if (cells.isNotEmpty) rows.add(OfficeRow(cells, number: number));
      }
      sheets.add(OfficeSection(sheet.attr('name') ?? path, rows));
    }
    return sheets;
  }

  Map<int, String> _formats() {
    const path = 'xl/styles.xml';
    if (archive.findFile(path) == null) return {};
    final styles = _xml(path);
    final formats = <String?, String?>{
      '9': '0%',
      '10': '0.00%',
      for (var i = 14; i <= 17; i++) '$i': 'yyyy-mm-dd',
      for (var i = 18; i <= 21; i++) '$i': 'hh:mm:ss',
      '22': 'yyyy-mm-dd hh:mm',
      for (final fmt in styles.all('numFmt'))
        fmt.attr('numFmtId'): fmt.attr('formatCode'),
    };
    final codes = <int, String>{};
    var i = 0;
    for (final xf
        in styles.all('cellXfs').firstOrNull?.childElements ??
            const <XmlElement>[]) {
      final format = formats[xf.attr('numFmtId')];
      if (format != null) codes[i] = format.toLowerCase();
      i++;
    }
    return codes;
  }

  String _format(String raw, String? format, bool date1904) {
    if (format == null) return raw;
    final n = double.tryParse(raw);
    if (n == null || !n.isFinite) return raw;
    if (format.endsWith('%')) {
      final digits = RegExp(r'\.(0+)%').firstMatch(format)?[1]?.length ?? 0;
      return '${(n * 100).toStringAsFixed(digits.clamp(0, 10))}%';
    }
    if (n < 0 || n > 2958465) return raw;
    final date = format.contains('yy') || format.contains('dd');
    final time = format.contains('h:') || format.contains('mm:ss');
    if (!date && !time) return raw;
    final epoch = date1904
        ? DateTime.utc(1904)
        : DateTime.utc(1899, 12, n < 60 ? 31 : 30);
    final stamp = epoch
        .add(Duration(seconds: (n * 86400).round()))
        .toIso8601String();
    return [
      if (date) stamp.substring(0, 10),
      if (time) stamp.substring(11, 19),
    ].join(' ');
  }
}

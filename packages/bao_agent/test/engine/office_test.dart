import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:bao_agent/office.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/harness.dart';

Uint8List _zip(Map<String, String> files) {
  final archive = Archive();
  files.forEach(
    (name, text) => archive.addFile(ArchiveFile.string(name, text)),
  );
  return ZipEncoder().encodeBytes(archive);
}

final _book = _zip({
  'xl/workbook.xml': '''<workbook xmlns:r="urn:rel"><sheets>
    <sheet name="部署" r:id="one"/><sheet name="隐藏" state="hidden" r:id="two"/>
    <sheet name="明细" r:id="three"/></sheets></workbook>''',
  'xl/_rels/workbook.xml.rels': '''<Relationships>
    <Relationship Id="one" Target="/xl/worksheets/sheet3.xml"/>
    <Relationship Id="three" Target="worksheets/sheet1.xml"/>
    </Relationships>''',
  'xl/worksheets/sheet3.xml': '''<worksheet><sheetData><row r="9">
    <c r="B9" t="s"><v>0</v></c><c r="AA9"><f>1+1</f><v>2</v></c>
    <c r="AB9" s="1"><v>0.5</v></c><c r="AC9" s="2"><v>45292</v></c>
    </row></sheetData></worksheet>''',
  'xl/worksheets/sheet1.xml': '''<worksheet><sheetData><row r="2">
    <c r="A2" t="inlineStr"><is><t>客户</t></is></c><c r="C2"><f>1+2</f></c>
    </row></sheetData></worksheet>''',
  'xl/sharedStrings.xml': '<sst><si><r><t>汇</t></r><r><t>总</t></r></si></sst>',
  'xl/styles.xml': '<styleSheet><cellXfs><xf/><xf numFmtId="10"/><xf numFmtId="14"/></cellXfs></styleSheet>',
});

void main() {
  test(
    'visible sheets in workbook order, sparse coordinates and stored values',
    () {
      final content = OfficeContent.parse(officeKind('Book.XLSX')!, _book);
      expect(content.sections.map((e) => e.name), ['部署', '明细']);
      expect(content.sections.first.rows.single.cells, {
        1: '汇总',
        26: '2',
        27: '50.00%',
        28: '2024-01-01',
      });
      expect(content.sections.last.rows.single.cells, {0: '客户', 2: '=1+2'});
      expect(content.lines.elementAt(1), contains('AA9=2'));
    },
  );

  test(
    'Word paragraphs and table text appear once. External media is ignored',
    () {
      final bytes = _zip({
        'word/document.xml':
            '''<w:document xmlns:w="urn:word" xmlns:r="urn:rel"><w:body>
      <w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>Text</w:t><w:tab/><w:t>two</w:t></w:r></w:p>
      <w:tbl><w:tr><w:tc><w:p><w:r><w:t>A</w:t></w:r></w:p></w:tc>
      <w:tc><w:p><w:r><w:t>B</w:t></w:r></w:p></w:tc></w:tr></w:tbl>
      <w:blip r:embed="one"/></w:body></w:document>''',
        'word/_rels/document.xml.rels': '<Relationships><Relationship Id="one" TargetMode="External" Target="https://example.com/image.png"/></Relationships>',
      });
      final content = OfficeContent.parse(
        OfficeKind.document,
        bytes,
        images: true,
      );
      expect(content.lines, ['Text\ttwo', 'A\tB']);
      expect(content.sections.single.rows.first.heading, isTrue);
    },
  );

  test('slides follow presentation relationships, not filename order', () {
    final bytes = _zip({
      'ppt/presentation.xml': '<presentation xmlns:r="urn:rel"><sldId id="7" r:id="a"/><sldId id="8" r:id="b"/></presentation>',
      'ppt/_rels/presentation.xml.rels': '<Relationships><Relationship Id="a" Target="slides/slide10.xml"/><Relationship Id="b" Target="slides/slide2.xml"/></Relationships>',
      'ppt/slides/slide10.xml': '<slide><p><t>first</t></p></slide>',
      'ppt/slides/slide2.xml': '<slide><p><t>next</t></p></slide>',
    });
    expect(OfficeContent.parse(OfficeKind.presentation, bytes).lines, [
      '[Slide 1]',
      'first',
      '[Slide 2]',
      'next',
    ]);
  });

  test(
    'Read handles Office mentions, offsets, limits and bad archives',
    () async {
      final h = await Harness.start();
      addTearDown(h.dispose);
      final path = p.join(h.cwd, 'book.xlsx');
      File(path).writeAsBytesSync(_book);
      File(p.join(h.cwd, 'bad.docx')).writeAsStringSync('not office');
      h.model.script.addAll([
        Reply.tools([
          ('Read', {'file_path': path, 'offset': 2, 'limit': 1}),
          ('Read', {'file_path': 'bad.docx'}),
        ]),
        Reply.text('ok'),
      ]);
      await h.turn('read @book.xlsx');
      final [sheet, bad] = h.toolResults;
      expect('${sheet['content']}', contains('B9=汇总'));
      expect('${sheet['content']}', contains('offset 3'));
      expect('${sheet['content']}', isNot(contains('客户')));
      expect(bad['is_error'], isTrue);
      expect('${h.model.turns.first.body}', contains('Office file'));
    },
  );
}

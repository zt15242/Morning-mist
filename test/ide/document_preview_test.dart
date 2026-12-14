import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:baocode/chat/side_panel/file_open.dart';
import 'package:baocode/chat/side_panel/file_preview.dart';
import 'package:baocode/ide/file_service.dart';
import 'package:baocode/ide/ide_document_preview.dart';
import 'package:baocode/ide/ide_workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart';

import 'workbench/fake_files.dart';

Uint8List _zip(Map<String, String> files) {
  final zip = Archive();
  files.forEach((name, xml) => zip.addFile(ArchiveFile.string(name, xml)));
  return ZipEncoder().encodeBytes(zip);
}

Future<void> _waitFor(WidgetTester tester, String text) async {
  for (var i = 0; i < 100 && find.text(text).evaluate().isEmpty; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump(const Duration(milliseconds: 16));
  }
  expect(find.text(text), findsOneWidget);
}

void main() {
  test('workbench opens and restores Office and PDF as media', () async {
    final workspace = IdeWorkspace('/p', files: TreeFiles({}));
    addTearDown(workspace.dispose);
    await workspace.open('/p/report.XLSX');
    await workspace.restore(['/p/a.docx', '/p/b.pptx', '/p/c.PDF']);
    expect(workspace.documents, hasLength(4));
    for (final doc in workspace.documents) {
      expect(doc.isMedia, isTrue);
      expect(doc.readOnly, isTrue);
      expect(doc.openError, isNull);
    }
    expect(ideIsDocumentPath('report.xlsx.txt'), isFalse);
  });

  testWidgets('chat opens bytes, switches sheets, filters and reloads', (
    tester,
  ) async {
    final files = TreeFiles({});
    var reads = 0;
    Future<Uint8List> read(String path) async {
      reads++;
      return _zip({
        'xl/workbook.xml': '<workbook xmlns:r="urn:r"><sheet name="Summary" r:id="a"/><sheet name="Details" r:id="b"/></workbook>',
        'xl/_rels/workbook.xml.rels': '<Relationships><Relationship Id="a" Target="a.xml"/><Relationship Id="b" Target="b.xml"/></Relationships>',
        'xl/a.xml':
            '<worksheet><row r="9"><c r="B9"><v>949</v></c></row></worksheet>',
        'xl/b.xml': '<worksheet><row><c><v>123</v></c></row><row><c><v>456</v></c></row></worksheet>',
      });
    }

    Widget preview(int reveal) => MaterialApp(
      home: Scaffold(
        body: FilePreview(
          request: const FileOpenRequest('/p/report.xlsx'),
          files: files,
          readBytes: read,
          reveal: reveal,
        ),
      ),
    );
    await tester.pumpWidget(preview(0));
    await _waitFor(tester, '949');
    expect(find.text('Plain Text'), findsNothing);
    expect(find.text('9'), findsOneWidget);
    await tester.tap(find.text('Details'));
    await tester.pump();
    expect(find.text('123'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '456');
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('123'), findsNothing);
    expect(reads, 1);
    await tester.pumpWidget(preview(1));
    await _waitFor(tester, '949');
    expect(reads, 2);
  });

  testWidgets(
    'PDF preview reads bytes, navigates and searches without a viewer app',
    (tester) async {
      // Avoid a path_provider platform channel in the test engine.
      Pdfrx.cacheDirectoryPath = Directory.systemTemp.path;
      final bytes = latin1.encode('''%PDF-1.4
1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
2 0 obj << /Type /Pages /Count 2 /Kids [3 0 R 4 0 R] /MediaBox [0 0 350 550] /Resources << /Font << /F1 5 0 R >> >> >> endobj
3 0 obj << /Type /Page /Parent 2 0 R /Contents 6 0 R >> endobj
4 0 obj << /Type /Page /Parent 2 0 R /Contents 6 0 R >> endobj
5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> endobj
6 0 obj << /Length 38 >> stream
BT /F1 18 Tf 10 480 Td (Hello) Tj ET
endstream
endobj
trailer << /Root 1 0 R /Size 7 >>
%%EOF
''');
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: IdeDocumentPreview(
              path: 'sample.pdf',
              files: TreeFiles({}),
              read: (_) async => bytes,
            ),
          ),
        ),
      );
      await _waitFor(tester, '1 / 2');
      await tester.tap(find.byTooltip('Next page'));
      await _waitFor(tester, '2 / 2');
      await tester.enterText(find.byType(TextField), 'Hello');
      await _waitFor(tester, '  1 / 2');
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  testWidgets('invalid file can be retried and replaced by another document', (
    tester,
  ) async {
    final files = TreeFiles({});
    var bad = true;
    Widget preview(String path) => MaterialApp(
      home: Scaffold(
        body: IdeDocumentPreview(
          path: path,
          files: files,
          read: (_) async => bad
              ? Uint8List(5)
              : _zip({
                  'word/document.xml':
                      '<document><p><t>First text</t></p></document>',
                  'ppt/presentation.xml': '<presentation xmlns:r="urn:r"><sldId r:id="a"/><sldId r:id="b"/></presentation>',
                  'ppt/_rels/presentation.xml.rels': '<Relationships><Relationship Id="a" Target="a.xml"/><Relationship Id="b" Target="b.xml"/></Relationships>',
                  'ppt/a.xml': '<slide><p><t>Page one</t></p></slide>',
                  'ppt/b.xml': '<slide><p><t>Page two</t></p></slide>',
                }),
        ),
      ),
    );
    await tester.pumpWidget(preview('word.docx'));
    await _waitFor(tester, 'Retry');
    bad = false;
    await tester.tap(find.text('Retry'));
    await tester.pump();
    await _waitFor(tester, 'First text');
    await tester.pumpWidget(preview('slides.pptx'));
    await _waitFor(tester, 'Page one');
    await tester.tap(find.byTooltip('Next page'));
    await tester.pump();
    expect(find.text('Page two'), findsOneWidget);
    expect(find.text('First text'), findsNothing);
  });
}

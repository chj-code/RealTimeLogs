import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/analytics/analytics_document_store.dart';

void main() {
  test('XLSX XML extraction handles UTF-8 and never extracts other files', () {
    final result = extractAnalyticsWorkbook(
      base64Decode(
        'UEsDBBQAAAAIAP1giV3OnpgTDQAAAAsAAAAPAAAAeGwvd29ya2Jvb2sueG1ssynPL8pOys/P1rcDAFBLAwQUAAAACAD9YIldgtkc1RIAAAAQAAAAGgAAAHhsL19yZWxzL3dvcmtib29rLnhtbC5yZWxzswlKzUksyczPK87ILCjWtwMAUEsDBBQAAAAIAP1giV1jw8GiFwAAAB0AAAAYAAAAeGwvd29ya3NoZWV0cy9zaGVldDEueG1ssynPL8ouzkhNLbF7smPts2ntNvoIEQBQSwMEFAAAAAgA/WCJXU5B1NYJAAAABwAAAA4AAAAuLi9vdXRzaWRlLnR4dMtMz8svSk0BAFBLAQIUAxQAAAAIAP1giV3OnpgTDQAAAAsAAAAPAAAAAAAAAAAAAACAAQAAAAB4bC93b3JrYm9vay54bWxQSwECFAMUAAAACAD9YIldgtkc1RIAAAAQAAAAGgAAAAAAAAAAAAAAgAE6AAAAeGwvX3JlbHMvd29ya2Jvb2sueG1sLnJlbHNQSwECFAMUAAAACAD9YIldY8PBohcAAAAdAAAAGAAAAAAAAAAAAAAAgAGEAAAAeGwvd29ya3NoZWV0cy9zaGVldDEueG1sUEsBAhQDFAAAAAgA/WCJXU5B1NYJAAAABwAAAA4AAAAAAAAAAAAAAIAB0QAAAC4uL291dHNpZGUudHh0UEsFBgAAAAAEAAQABwEAAAYBAAAAAA==',
      ),
    );
    expect(result.length, 3);
    expect(result['xl/worksheets/sheet1.xml'], contains('中文'));
    expect(result.keys, isNot(contains('../outside.txt')));
  });
  test('invalid and truncated workbooks fail', () {
    expect(
      () => extractAnalyticsWorkbook(Uint8List(25)),
      throwsFormatException,
    );
    final bytes = base64Decode(
      'UEsDBBQAAAAIAP1giV3OnpgTDQAAAAsAAAAPAAAAeGwvd29ya2Jvb2sueG1ssynPL8pOys/P1rcDAFBLAwQUAAAACAD9YIldgtkc1RIAAAAQAAAAGgAAAHhsL19yZWxzL3dvcmtib29rLnhtbC5yZWxzswlKzUksyczPK87ILCjWtwMAUEsDBBQAAAAIAP1giV1jw8GiFwAAAB0AAAAYAAAAeGwvd29ya3NoZWV0cy9zaGVldDEueG1ssynPL8ouzkhNLbF7smPts2ntNvoIEQBQSwMEFAAAAAgA/WCJXU5B1NYJAAAABwAAAA4AAAAuLi9vdXRzaWRlLnR4dMtMz8svSk0BAFBLAQIUAxQAAAAIAP1giV3OnpgTDQAAAAsAAAAPAAAAAAAAAAAAAACAAQAAAAB4bC93b3JrYm9vay54bWxQSwECFAMUAAAACAD9YIldgtkc1RIAAAAQAAAAGgAAAAAAAAAAAAAAgAE6AAAAeGwvX3JlbHMvd29ya2Jvb2sueG1sLnJlbHNQSwECFAMUAAAACAD9YIldY8PBohcAAAAdAAAAGAAAAAAAAAAAAAAAgAGEAAAAeGwvd29ya3NoZWV0cy9zaGVldDEueG1sUEsBAhQDFAAAAAgA/WCJXU5B1NYJAAAABwAAAA4AAAAAAAAAAAAAAIAB0QAAAC4uL291dHNpZGUudHh0UEsFBgAAAAAEAAQABwEAAAYBAAAAAA==',
    );
    expect(
      () => extractAnalyticsWorkbook(bytes.sublist(0, 100)),
      throwsFormatException,
    );
  });
  test(
    'snapshot survives restart and invalid replacement preserves old data',
    () async {
      final dir = await Directory.systemTemp.createTemp('analytics-doc-test');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/docs.json');
      final store = AnalyticsDocumentStore(file);
      expect(await store.load(), isNull);
      final doc = {'version': 1, 'name': '埋点.xlsx', 'rows': []};
      await store.save(doc);
      expect(await AnalyticsDocumentStore(file).load(), doc);
      await expectLater(store.save({'version': 2}), throwsFormatException);
      expect(await store.load(), doc);
      await store.save({...doc, 'name': '更新.xlsx'});
      expect((await store.load() as Map)['name'], '更新.xlsx');
      await store.clear();
      expect(await store.load(), isNull);
    },
  );
  test(
    'interrupted replacement recovers backup and never commits temporary data',
    () async {
      final dir = await Directory.systemTemp.createTemp('analytics-recovery');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/doc.json');
      final backup = File('${file.path}.bak');
      final temp = File('${file.path}.tmp');
      final old = {'version': 1, 'name': 'old', 'rows': []};
      await backup.writeAsString(jsonEncode(old));
      await temp.writeAsString('{broken');
      final store = AnalyticsDocumentStore(file);
      expect(await store.load(), old);
      await file.writeAsString('{corrupt');
      expect(await store.load(), old);
      final next = {'version': 1, 'name': 'next', 'rows': []};
      await store.save(next);
      expect(await store.load(), next);
      expect(jsonDecode(await backup.readAsString()), old);
      await store.clear();
      expect(await AnalyticsDocumentStore(file).load(), isNull);
      expect(await backup.exists(), false);
      expect(await temp.exists(), false);
    },
  );
  test('concurrent saves and clear execute in request order', () async {
    final dir = await Directory.systemTemp.createTemp('analytics-serial');
    addTearDown(() => dir.delete(recursive: true));
    final store = AnalyticsDocumentStore(File('${dir.path}/doc.json'));
    await Future.wait([
      store.save({'version': 1, 'name': 'one', 'rows': []}),
      store.save({'version': 1, 'name': 'two', 'rows': []}),
      store.clear(),
    ]);
    expect(await store.load(), isNull);
  });
  test('rename failure restores previous snapshot immediately', () async {
    final dir = await Directory.systemTemp.createTemp(
      'analytics-failed-rename',
    );
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/doc.json');
    final old = {'version': 1, 'name': 'old', 'rows': []};
    await file.writeAsString(jsonEncode(old));
    final store = AnalyticsDocumentStore(_FailReplacementFile(file));
    await expectLater(
      store.save({'version': 1, 'name': 'new', 'rows': []}),
      throwsA(isA<FileSystemException>()),
    );
    expect(jsonDecode(await file.readAsString()), old);
    expect(await AnalyticsDocumentStore(file).load(), old);
  });
}

// Inject a missing rename source after the old file is removed.
class _FailReplacementFile implements File {
  _FailReplacementFile(this.actual);
  final File actual;
  @override
  String get path => actual.path;
  @override
  Directory get parent => actual.parent;
  @override
  Future<bool> exists() => actual.exists();
  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      actual.readAsString(encoding: encoding);
  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) => actual.writeAsString(
    contents,
    mode: mode,
    encoding: encoding,
    flush: flush,
  );
  @override
  Future<File> delete({bool recursive = false}) async {
    await actual.delete(recursive: recursive);
    await File('$path.tmp').delete();
    return actual;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

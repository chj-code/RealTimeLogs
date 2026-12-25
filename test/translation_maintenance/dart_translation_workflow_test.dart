import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/translation_maintenance/dart_translation_collaboration.dart';
import 'package:flutter_app_console/translation_maintenance/dart_translation_editor.dart';
import 'package:flutter_app_console/translation_maintenance/dart_translation_merge.dart';
import 'package:flutter_app_console/translation_maintenance/dart_translation_reader.dart';

// Uses the App extractor against a temporary project, never the original source.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final app = Platform.environment['FAC_TEST_APP'];
  test(
    'invite, edit, submit, merge, write source and receive final text',
    () async {
      final dir = await Directory.systemTemp.createTemp('fac_workflow_');
      final root = Directory('${dir.path}/project');
      final scripts = Directory('${root.path}/tool/l10n');
      await scripts.create(recursive: true);
      for (final name in ['dart_source.py', 'extract_dart.dart']) {
        await File('$app/tool/l10n/$name').copy('${scripts.path}/$name');
      }
      final source = File('${root.path}/lib/lang/texts/l10n.dart');
      await source.parent.create(recursive: true);
      await source.writeAsString('''class L10n {
  static const common = _Common();
}
class _Common {
  const _Common();
  // Keep the surrounding source intact.
  String get title => L10n.resolve("标题", "Title");
}
''');
      final sdk = await Directory(
        '$app/.fvm/flutter_sdk',
      ).resolveSymbolicLinks();
      final reader = DartTranslationReader();
      final host = DartTranslationCollaboration(File('${dir.path}/host.json'));
      final guest = DartTranslationCollaboration(
        File('${dir.path}/guest.json'),
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen(guest.accept);
      addTearDown(() async {
        host.dispose();
        guest.dispose();
        reader.cancel();
        await server.close(force: true);
        await dir.delete(recursive: true);
      });
      await host.restore();
      await guest.restore();
      final initial = await reader.read(root.path, sdk: sdk);
      await host.publish(root.path, 'Fixture', 'main', initial['entries']);
      guest.onInvite = (_) async => true;
      await host.invite('127.0.0.1', server.port, editable: true);
      Future<void> waitFor(bool Function() ready) async {
        for (var i = 0; i < 100 && !ready(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(ready(), isTrue);
      }

      await waitFor(() => guest.remote != null);
      await guest.edit('common.title', {'zh': '新标题', 'en': 'New title'});
      await guest.submit(['common.title']);
      final submission = host.inbox.values.single;
      final rows = translationMergeRows(
        submission['changes'],
        initial['entries'],
        {},
      );
      expect(rows.single['conflict'], isFalse);
      final editor = DartTranslationEditor(
        storage: File('${dir.path}/drafts.json'),
      );
      await editor.load(root.path);
      editor.drafts = translationCopy(submission['changes']);
      await editor.persist();
      await host.markSubmission(submission['id'], 'merged');
      final saved = await editor.save(
        ['common.title'],
        python: 'python3',
        sdk: sdk,
      );
      await host.publish(root.path, 'Fixture', 'main', saved['entries']);
      await host.markSubmission(submission['id'], 'written');
      await waitFor(
        () => guest.submitted[submission['id']]['status'] == 'written',
      );
      expect(translationValues(guest.viewEntries['common.title']), {
        'zh': '新标题',
        'en': 'New title',
      });
      expect(
        await source.readAsString(),
        contains('// Keep the surrounding source intact.'),
      );
      expect(await source.readAsString(), contains('New title'));
      expect(guest.drafts, isEmpty);
    },
    skip: app == null ? 'Set FAC_TEST_APP to the App extractor project' : false,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}

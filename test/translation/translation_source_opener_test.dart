import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/translation/translation_source_opener.dart';

void main() {
  test(
    'source opening validates project boundaries and line numbers',
    () async {
      final temp = await Directory.systemTemp.createTemp('fac_source_open');
      addTearDown(() => temp.delete(recursive: true));
      final root = await Directory('${temp.path}/project').create();
      final file = await File(
        '${root.path}/sample.dart',
      ).writeAsString('// test');
      expect(
        await TranslationSourceOpener.validate(root.path, 'sample.dart', 12),
        await file.resolveSymbolicLinks(),
      );
      for (final path in ['../outside.dart', '/sample.dart', 'sample.txt']) {
        await expectLater(
          TranslationSourceOpener.validate(root.path, path, 1),
          throwsArgumentError,
        );
      }
      await expectLater(
        TranslationSourceOpener.validate(root.path, 'sample.dart', 0),
        throwsArgumentError,
      );
      if (!Platform.isWindows) {
        final outside = await File(
          '${temp.path}/outside.dart',
        ).writeAsString('// outside');
        await Link('${root.path}/linked.dart').create(outside.path);
        await expectLater(
          TranslationSourceOpener.validate(root.path, 'linked.dart', 1),
          throwsArgumentError,
        );
      }
    },
  );
}

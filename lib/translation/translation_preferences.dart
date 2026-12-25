import 'dart:convert';
import 'dart:io';

import '../core/app_support_paths.dart';
import 'translation_collaborator_window.dart';

/// 桌面偏好不写入被编辑项目，不随项目 Git 提交。
class TranslationPreferences {
  TranslationPreferences({File? file}) : file = file ?? defaultFile;
  final File file;
  static File get defaultFile {
    final folder = AppSupportPaths.root;
    final session = TranslationCollaboratorWindow.session;
    final profile = session == null ? folder : '$folder/collaborators/$session';
    return File('$profile/translation_preferences.json');
  }

  Future<Map<String, dynamic>> load() async {
    if (!await file.exists()) return {};
    return Map<String, dynamic>.from(
      jsonDecode(await file.readAsString()) as Map,
    );
  }

  Future<void> _writes = Future.value();
  Future<void> save(String? project, bool search, {String? python}) {
    final data = jsonEncode({
      'project': project,
      'searchReferences': search,
      'python': python,
    });
    final write = _writes.then((_) async {
      await file.parent.create(recursive: true);
      await file.writeAsString(data, flush: true);
    });
    _writes = write.catchError((Object _) {});
    return write;
  }
}

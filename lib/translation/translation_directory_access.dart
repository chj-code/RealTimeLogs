import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';

/// macOS 通过原生面板选择项目目录；非沙箱下路径可直接使用，bookmark 仅为兼容保留。
class TranslationDirectoryAccess {
  static const _channel = MethodChannel(
    'flutter_app_console/translation_directory',
  );

  /// 可选：浏览 Python 安装根目录并尝试填入 bin/python3（不改当前翻译项目）。
  Future<String?> authorizePython() async {
    if (!Platform.isMacOS) return null;
    return _channel.invokeMethod<String>('authorizePython');
  }

  Future<String?> restorePython() async {
    if (!Platform.isMacOS) return null;
    return _channel.invokeMethod<String>('restorePython');
  }

  Future<String?> pick({String? initialPath}) async {
    if (Platform.isMacOS) {
      return _channel.invokeMethod<String>('pick', {
        'initialPath': initialPath,
      });
    }
    return (await FilePicker.pickDirectory(
      dialogTitle: '选择包含 localization 的项目根目录',
    ))?.toFilePath();
  }

  /// 旧版目录恢复兼容接口；刷新流程不调用此方法，不会隐式选择目录。
  Future<String?> restoreOrPick(String path) async {
    try {
      return await restore(path);
    } on PlatformException catch (error) {
      if (error.code != 'authorization_required' &&
          error.code != 'directory_access') {
        rethrow;
      }
      return pick(initialPath: path);
    }
  }

  Future<String> restore(String path) async {
    if (!Platform.isMacOS) return path;
    final restored = await _channel.invokeMethod<String>('restore', {
      'path': path,
    });
    if (restored == null) throw StateError('项目目录授权已失效，请重新选择项目');
    return restored;
  }
}

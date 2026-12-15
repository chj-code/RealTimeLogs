import 'dart:io';
import 'package:flutter_app_console/translation/translation_paths.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('isPathInside 接受子路径并拒绝旁路目录', () {
    final sep = Platform.pathSeparator;
    final root = Platform.isWindows ? r'C:\work\app' : '/work/app';
    final child = '$root${sep}localization${sep}a.json';
    final sibling = Platform.isWindows ? r'C:\work\app-other\a.json' : '/work/app-other/a.json';
    expect(isPathInside(child, root), isTrue);
    expect(isPathInside(root, root), isTrue);
    expect(isPathInside(sibling, root), isFalse);
  });

  test('Windows 路径大小写不影响判定', () {
    if (!Platform.isWindows) return;
    expect(
      isPathInside(r'c:\Work\App\localization\a.json', r'C:\work\app'),
      isTrue,
    );
  }, skip: !Platform.isWindows);
}

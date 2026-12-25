import 'dart:convert';
import 'dart:io';

import 'package:flutter_app_console/packaging/packaging_app_info.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('读取 pubspec 版本号与编译号', () async {
    final dir = await Directory.systemTemp.createTemp('fac_pubspec_');
    try {
      await File('${dir.path}/pubspec.yaml').writeAsString('''
name: demo_app
description: test
version: 2.4.1+88
environment:
  sdk: ">=3.0.0 <4.0.0"
''');
      final info = await PackagingAppInfo.readPubspec(dir.path);
      expect(info?.version, '2.4.1');
      expect(info?.buildNumber, '88');
      expect(info?.appName, 'demo_app');
      expect(info?.source, 'pubspec');
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('合并时产物信息优先于 pubspec', () {
    final merged = PackagingAppInfo.merge(
      const PackagingAppInfo(
        version: '3.0.0',
        buildNumber: '9',
        source: 'artifact',
      ),
      const PackagingAppInfo(
        version: '2.0.0',
        buildNumber: '1',
        appName: 'demo',
        source: 'pubspec',
      ),
    );
    expect(merged.version, '3.0.0');
    expect(merged.buildNumber, '9');
    expect(merged.appName, 'demo');
    expect(merged.source, 'artifact');
  });

  test('解析 INTERNAL_BUILD_ID 中的提交号与时间', () {
    final internal = PackagingAppInfo.parseInternalBuildId(
      'a1b2c3d4-2512121530',
    );
    expect(internal.commitShort, 'a1b2c3d4');
    expect(internal.buildStamp, '2025-12-12 15:30');

    final release = PackagingAppInfo.parseInternalBuildId('202612121530');
    expect(release.commitShort, isNull);
    expect(release.buildStamp, '2026-12-12 15:30');
  });

  test('aapt badging 行可解析含 n 的 versionCode', () {
    const line =
        "package: name='com.demo.app' versionCode='12' versionName='1.2.3'";
    final match = RegExp(
      r"package: name='([^']*)'[^\n]*versionCode='([^']*)'[^\n]*versionName='([^']*)'",
    ).firstMatch(line);
    expect(match?.group(1), 'com.demo.app');
    expect(match?.group(2), '12');
    expect(match?.group(3), '1.2.3');
  });

  test('读取产物侧车中的 git 与构建编号', () async {
    final dir = await Directory.systemTemp.createTemp('fac_sidecar_');
    try {
      final apk = File('${dir.path}/app.apk');
      await apk.writeAsString('fake');
      await File('${apk.path}.json').writeAsString(jsonEncode({
        'commit': 'abcdef0123456789',
        'internal_build_id': 'abcdef01-2512121530',
        'finished_at': '2025-12-12T07:30:00Z',
      }));
      final info = await PackagingAppInfo.readArtifactSidecar(apk.path);
      expect(info?.internalBuildId, 'abcdef01-2512121530');
      expect(info?.gitCommit, 'abcdef0123456789');
      expect(info?.gitCommitShort, 'abcdef01');
      expect(info?.buildStamp, '2025-12-12 15:30');
      expect(info?.source, 'sidecar');
    } finally {
      await dir.delete(recursive: true);
    }
  });
}

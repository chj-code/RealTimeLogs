import 'dart:convert';
import 'dart:io';

import 'package:flutter_app_console/packaging/build_iot_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory project;
  late String sep;

  File write(String relative, String content) {
    final file = File('${project.path}$sep${relative.replaceAll('/', sep)}');
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content);
    return file;
  }

  setUp(() {
    sep = Platform.pathSeparator;
    project = Directory.systemTemp.createTempSync('build_iot_store_');
  });
  tearDown(() => project.deleteSync(recursive: true));

  test('安装包与构建记录合并为一项，孤立记录、日志目录分别归类', () async {
    final ipa = write('build_iot/packages/iot-qa-1.2.0+28.ipa', 'x' * 100);
    write(
      'build_iot/packages/iot-qa-1.2.0+28.ipa.json',
      jsonEncode({
        'environment': 'qa',
        'channel': 'internal',
        'branch': 'main',
        'commit': '0123456789abcdef',
        'notes': '修复登录',
      }),
    );
    write('build_iot/packages/old.apk.json', '{"environment":"prod"}');
    write('build_iot/packages/half.aab.partial', 'p');
    write('build_iot/packages/.DS_Store', '');
    write('build_iot/logs/ipa/a.log', 'log');
    write('build_iot/logs/apk/b.log', 'log!!');
    write('build_iot/symbols/ios/x.sym', 'sym');

    final result = await BuildIotStore(project.path).scan(inUse: {ipa.path});
    final items = (result['items'] as List).cast<Map<String, dynamic>>();
    Map<String, dynamic> byName(String name) =>
        items.firstWhere((item) => item['name'] == name);

    final package = byName('iot-qa-1.2.0+28.ipa');
    expect(package['category'], 'package');
    expect(package['kind'], 'ipa');
    expect(package['version'], '1.2.0+28');
    expect(package['inUse'], isTrue);
    expect(package['size'], greaterThan(100));
    expect(package['meta']['commit'], '01234567');
    expect(package['meta']['environment'], 'qa');
    expect(byName('old.apk.json')['category'], 'orphan');
    expect(byName('half.aab.partial')['category'], 'partial');
    expect(byName('logs/apk')['files'], 1);
    expect(byName('symbols/ios')['category'], 'symbols');
    expect(
      items.where((item) => item['name'].toString().contains('DS_Store')),
      isEmpty,
    );
    expect((result['totals'] as Map)['logs'], 8);
  });

  test('删除安装包会连带构建记录，拒绝 build_iot 之外和目录本身', () async {
    final ipa = write('build_iot/packages/a.ipa', 'abc');
    final sidecar = write('build_iot/packages/a.ipa.json', '{}');
    final logs = write('build_iot/logs/ipa/a.log', 'log').parent;
    final outside = write('keep.txt', 'keep');
    final store = BuildIotStore(project.path);

    final result = await store.delete([
      ipa.path,
      logs.path,
      outside.path,
      store.directory.path,
      '${store.directory.path}$sep..${sep}keep.txt',
    ]);

    expect(result['deleted'], 2);
    expect(result['freed'], 3 + 2 + 3);
    expect((result['failed'] as List).length, 3);
    expect(ipa.existsSync(), isFalse);
    expect(sidecar.existsSync(), isFalse);
    expect(logs.existsSync(), isFalse);
    expect(outside.existsSync(), isTrue);
    expect(store.directory.existsSync(), isTrue);
  });

  test('拒绝把目录末尾的空名称、点和上级目录当成删除目标', () {
    final dir = write('build_iot/logs/a.log', 'a').parent;
    final store = BuildIotStore(project.path);
    for (final suffix in ['', '.', '..']) {
      expect(store.contained('${dir.path}$sep$suffix'), isNull);
    }
  });

  test('macOS 删除带反斜杠的文件时保留同目录下同后缀的文件', () async {
    if (Platform.isWindows) return;
    final selected = write(r'build_iot/logs/run\keep.log', 'selected');
    final keep = write('build_iot/logs/keep.log', 'keep');
    final result = await BuildIotStore(project.path).delete([selected.path]);
    expect(result['deleted'], 1);
    expect(selected.existsSync(), isFalse);
    expect(keep.readAsStringSync(), 'keep');
  });

  test('归档根目录本身是链接时不删除链接目标内文件', () async {
    if (Platform.isWindows) return;
    final keep = write('outside/keep.txt', 'keep');
    final store = BuildIotStore(project.path);
    Link(store.directory.path).createSync(keep.parent.path);
    expect(store.contained('${store.directory.path}${sep}keep.txt'), isNull);
  });

  test('经符号链接指向外部的目录不能被当作内部路径', () async {
    if (Platform.isWindows) return;
    final outside = write('outside/secret.txt', 'secret');
    Directory('${project.path}${sep}build_iot').createSync();
    Link(
      '${project.path}${sep}build_iot${sep}escape',
    ).createSync(outside.parent.path);
    final store = BuildIotStore(project.path);

    final result = await store.delete([
      '${store.directory.path}${sep}escape${sep}secret.txt',
    ]);
    expect(result['deleted'], 0);
    expect(outside.existsSync(), isTrue);

    await store.delete(['${store.directory.path}${sep}escape']);
    expect(Link('${store.directory.path}${sep}escape').existsSync(), isFalse);
    expect(outside.existsSync(), isTrue);
  });
}

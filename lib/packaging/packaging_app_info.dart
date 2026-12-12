import 'dart:convert';
import 'dart:io';

/// 打包产物 / 项目里与 App 内展示相关的版本信息。
class PackagingAppInfo {
  const PackagingAppInfo({
    this.version,
    this.buildNumber,
    this.appName,
    this.packageId,
    this.internalBuildId,
    this.gitCommit,
    this.gitCommitShort,
    this.buildStamp,
    this.source,
  });

  /// 对外版本号（versionName / CFBundleShortVersionString）。
  final String? version;

  /// 编译号（versionCode / CFBundleVersion）。
  final String? buildNumber;

  /// 应用显示名。
  final String? appName;

  /// 包名 / Bundle ID。
  final String? packageId;

  /// 脚本注入 App 的 INTERNAL_BUILD_ID（关于我们构建编号）。
  /// 内测/公测形如 `a1b2c3d4-2512121500`；上线包多为 `yyyyMMddHHmm`。
  final String? internalBuildId;

  /// 完整 Git 提交。
  final String? gitCommit;

  /// 短提交号（通常 8 位，与构建编号前缀一致）。
  final String? gitCommitShort;

  /// 编入构建编号的时间（本地可读）。
  final String? buildStamp;

  /// 来源：sidecar / artifact / job / pubspec。
  final String? source;

  bool get isEmpty =>
      (version == null || version!.isEmpty) &&
      (buildNumber == null || buildNumber!.isEmpty) &&
      (appName == null || appName!.isEmpty) &&
      (packageId == null || packageId!.isEmpty) &&
      (internalBuildId == null || internalBuildId!.isEmpty) &&
      (gitCommit == null || gitCommit!.isEmpty) &&
      (gitCommitShort == null || gitCommitShort!.isEmpty) &&
      (buildStamp == null || buildStamp!.isEmpty);

  Map<String, dynamic> toJson() => {
    if (version != null && version!.isNotEmpty) 'version': version,
    if (buildNumber != null && buildNumber!.isNotEmpty)
      'buildNumber': buildNumber,
    if (appName != null && appName!.isNotEmpty) 'appName': appName,
    if (packageId != null && packageId!.isNotEmpty) 'packageId': packageId,
    if (internalBuildId != null && internalBuildId!.isNotEmpty)
      'internalBuildId': internalBuildId,
    if (gitCommit != null && gitCommit!.isNotEmpty) 'gitCommit': gitCommit,
    if (gitCommitShort != null && gitCommitShort!.isNotEmpty)
      'gitCommitShort': gitCommitShort,
    if (buildStamp != null && buildStamp!.isNotEmpty) 'buildStamp': buildStamp,
    if (source != null && source!.isNotEmpty) 'source': source,
  };

  static PackagingAppInfo? fromJson(Object? raw, {bool loose = false}) {
    if (raw is! Map) return null;
    final internalBuildId = _pick(raw, const [
      'internalBuildId',
      'internal_build_id',
      'build_id',
      'buildId',
    ]);
    final gitCommit = _pick(raw, const [
      'gitCommit',
      'commit',
      'git_commit',
      'gitHash',
      'git_hash',
    ]);
    final parsed = parseInternalBuildId(internalBuildId);
    final info = PackagingAppInfo(
      version: _pick(raw, const [
        'version',
        'version_name',
        'versionName',
        'build_name',
        'buildName',
        'app_version',
        'appVersion',
      ]),
      buildNumber: _pick(raw, [
        'buildNumber',
        'build_number',
        'version_code',
        'versionCode',
        if (loose) 'build',
      ]),
      appName: _pick(raw, [
        'appName',
        'app_name',
        'display_name',
        'displayName',
        if (loose) 'name',
      ]),
      packageId: _pick(raw, const [
        'packageId',
        'package_id',
        'bundle_id',
        'bundleId',
        'applicationId',
        'application_id',
      ]),
      internalBuildId: internalBuildId,
      gitCommit: gitCommit,
      gitCommitShort:
          _pick(raw, const ['gitCommitShort', 'git_commit_short']) ??
          parsed.commitShort ??
          _shortCommit(gitCommit),
      buildStamp:
          _pick(raw, const [
            'buildStamp',
            'build_stamp',
            'build_time',
            'buildTime',
          ]) ??
          parsed.buildStamp ??
          _formatIsoStamp(
            _pick(raw, const ['finished_at', 'started_at', 'finishedAt', 'startedAt']),
          ),
      source: raw['source']?.toString(),
    );
    return info.isEmpty ? null : info;
  }

  static PackagingAppInfo merge(
    PackagingAppInfo? preferred,
    PackagingAppInfo? fallback,
  ) {
    if (preferred == null || preferred.isEmpty) {
      return fallback ?? const PackagingAppInfo();
    }
    if (fallback == null || fallback.isEmpty) return preferred;
    return PackagingAppInfo(
      version: _nonEmpty(preferred.version) ?? fallback.version,
      buildNumber: _nonEmpty(preferred.buildNumber) ?? fallback.buildNumber,
      appName: _nonEmpty(preferred.appName) ?? fallback.appName,
      packageId: _nonEmpty(preferred.packageId) ?? fallback.packageId,
      internalBuildId:
          _nonEmpty(preferred.internalBuildId) ?? fallback.internalBuildId,
      gitCommit: _nonEmpty(preferred.gitCommit) ?? fallback.gitCommit,
      gitCommitShort:
          _nonEmpty(preferred.gitCommitShort) ?? fallback.gitCommitShort,
      buildStamp: _nonEmpty(preferred.buildStamp) ?? fallback.buildStamp,
      source: preferred.source ?? fallback.source,
    );
  }

  /// 解析脚本注入的 INTERNAL_BUILD_ID。
  static ({String? commitShort, String? buildStamp}) parseInternalBuildId(
    String? raw,
  ) {
    final text = raw?.trim() ?? '';
    if (text.isEmpty) return (commitShort: null, buildStamp: null);
    final withGit = RegExp(
      r'^([0-9a-fA-F]{7,40})-(\d{10})$',
    ).firstMatch(text);
    if (withGit != null) {
      return (
        commitShort: withGit.group(1),
        buildStamp: _formatCompactStamp(withGit.group(2)!),
      );
    }
    final release = RegExp(r'^(\d{12})$').firstMatch(text);
    if (release != null) {
      return (
        commitShort: null,
        buildStamp: _formatCompactStamp(release.group(1)!),
      );
    }
    return (commitShort: null, buildStamp: null);
  }

  /// 读取项目 pubspec.yaml 的 name / version(+build)。
  static Future<PackagingAppInfo?> readPubspec(String root) async {
    final file = File('$root/pubspec.yaml');
    if (!await file.exists()) return null;
    try {
      final text = await file.readAsString();
      String? name;
      String? versionLine;
      for (final raw in const LineSplitter().convert(text)) {
        final line = raw.trimRight();
        if (line.startsWith('#')) continue;
        final nameMatch = RegExp(r'^name:\s*(.+)\s*$').firstMatch(line);
        if (nameMatch != null) {
          name = nameMatch.group(1)?.trim().replaceAll(RegExp(r'''^['"]|['"]$'''), '');
          continue;
        }
        final versionMatch = RegExp(r'^version:\s*(.+)\s*$').firstMatch(line);
        if (versionMatch != null) {
          versionLine = versionMatch
              .group(1)
              ?.trim()
              .replaceAll(RegExp(r'''^['"]|['"]$'''), '');
        }
      }
      if (versionLine == null || versionLine.isEmpty) {
        if (name == null || name.isEmpty) return null;
        return PackagingAppInfo(appName: name, source: 'pubspec');
      }
      final parts = versionLine.split('+');
      final version = parts.first.trim();
      final build = parts.length > 1 ? parts.sublist(1).join('+').trim() : '';
      return PackagingAppInfo(
        version: version.isEmpty ? null : version,
        buildNumber: build.isEmpty ? null : build,
        appName: name,
        source: 'pubspec',
      );
    } catch (_) {
      return null;
    }
  }

  /// 优先读产物侧车 / 内嵌信息，其次任务字段；可选再回退 pubspec。
  /// [allowPubspec] 为 false 时不把当前工程版本拼进历史/产物信息。
  static Future<PackagingAppInfo?> resolve({
    required String? root,
    Map<String, dynamic>? job,
    Map<String, dynamic>? buildJob,
    List<dynamic>? artifacts,
    bool allowPubspec = true,
  }) async {
    PackagingAppInfo? fromJob;
    for (final source in [buildJob, job]) {
      if (source == null) continue;
      fromJob =
          fromJson(source['app_info'] ?? source['appInfo'], loose: true) ??
          fromJson(source);
      if (fromJob != null && !fromJob.isEmpty) break;
    }

    PackagingAppInfo? fromSidecar;
    PackagingAppInfo? fromBinary;
    for (final item in artifacts ?? const []) {
      if (item is! Map) continue;
      final path = item['path'] as String?;
      if (path == null || path.isEmpty) continue;
      fromSidecar ??= await readArtifactSidecar(path);
      fromBinary ??= await readArtifact(path);
      if (fromSidecar != null && fromBinary != null) break;
    }

    PackagingAppInfo? fromPubspec;
    if (allowPubspec && root != null && root.isNotEmpty) {
      fromPubspec = await readPubspec(root);
    }

    final merged = merge(
      fromSidecar,
      merge(fromBinary, merge(fromJob, fromPubspec)),
    );
    return merged.isEmpty ? null : merged;
  }

  /// 读取构建脚本写在产物旁的 `xxx.apk.json` / `xxx.ipa.json`。
  static Future<PackagingAppInfo?> readArtifactSidecar(String path) async {
    final file = File('$path.json');
    if (!await file.exists()) return null;
    try {
      final raw = jsonDecode(await file.readAsString());
      final info = fromJson(raw);
      if (info == null) return null;
      return PackagingAppInfo(
        version: info.version,
        buildNumber: info.buildNumber,
        appName: info.appName,
        packageId: info.packageId,
        internalBuildId: info.internalBuildId,
        gitCommit: info.gitCommit,
        gitCommitShort: info.gitCommitShort,
        buildStamp: info.buildStamp,
        source: 'sidecar',
      );
    } catch (_) {
      return null;
    }
  }

  static Future<PackagingAppInfo?> readArtifact(String path) async {
    final lower = path.toLowerCase();
    if (lower.endsWith('.ipa')) return _readIpa(path);
    if (lower.endsWith('.apk')) return _readApk(path);
    return null;
  }

  static Future<PackagingAppInfo?> _readIpa(String path) async {
    if (!await File(path).exists()) return null;
    try {
      final listed = await Process.run('unzip', ['-Z1', path]);
      if (listed.exitCode != 0) return null;
      final plistEntry = const LineSplitter()
          .convert('${listed.stdout}')
          .map((line) => line.trim())
          .firstWhere(
            (line) => RegExp(
              r'^Payload/[^/]+\.app/Info\.plist$',
              caseSensitive: false,
            ).hasMatch(line),
            orElse: () => '',
          );
      if (plistEntry.isEmpty) return null;
      final extract = await Process.run('unzip', ['-p', path, plistEntry]);
      if (extract.exitCode != 0) return null;
      final bytes = extract.stdout is List<int>
          ? extract.stdout as List<int>
          : utf8.encode('${extract.stdout}');
      final xml = await _plistToXml(bytes);
      if (xml == null || xml.isEmpty) return null;
      return PackagingAppInfo(
        version: _plistString(xml, 'CFBundleShortVersionString'),
        buildNumber: _plistString(xml, 'CFBundleVersion'),
        appName:
            _plistString(xml, 'CFBundleDisplayName') ??
            _plistString(xml, 'CFBundleName'),
        packageId: _plistString(xml, 'CFBundleIdentifier'),
        source: 'artifact',
      );
    } catch (_) {
      return null;
    }
  }

  static Future<String?> _plistToXml(List<int> bytes) async {
    try {
      final dir = await Directory.systemTemp.createTemp('fac_ipa_plist_');
      try {
        final bin = File('${dir.path}/Info.plist');
        await bin.writeAsBytes(bytes, flush: true);
        final converted = await Process.run('plutil', [
          '-convert',
          'xml1',
          '-o',
          '-',
          bin.path,
        ]);
        if (converted.exitCode != 0) {
          // 已是 XML 时直接返回。
          final text = utf8.decode(bytes, allowMalformed: true);
          return text.contains('<plist') ? text : null;
        }
        return '${converted.stdout}';
      } finally {
        await dir.delete(recursive: true);
      }
    } catch (_) {
      final text = utf8.decode(bytes, allowMalformed: true);
      return text.contains('<plist') ? text : null;
    }
  }

  static String? _plistString(String xml, String key) {
    final match = RegExp(
      '<key>${RegExp.escape(key)}</key>\\s*<string>([^<]*)</string>',
      caseSensitive: false,
    ).firstMatch(xml);
    final value = match?.group(1)?.trim();
    return (value == null || value.isEmpty) ? null : value;
  }

  static Future<PackagingAppInfo?> _readApk(String path) async {
    if (!await File(path).exists()) return null;
    final aapt = await _findAapt();
    if (aapt == null) return null;
    try {
      final result = await Process.run(aapt, ['dump', 'badging', path]);
      if (result.exitCode != 0) return null;
      final text = '${result.stdout}\n${result.stderr}';
      final package = RegExp(
        r"package: name='([^']*)'[^\n]*versionCode='([^']*)'[^\n]*versionName='([^']*)'",
      ).firstMatch(text);
      final label = RegExp(r"application-label(?:-zh)?:'([^']*)'").firstMatch(
        text,
      );
      final info = PackagingAppInfo(
        packageId: package?.group(1),
        buildNumber: package?.group(2),
        version: package?.group(3),
        appName: label?.group(1),
        source: 'artifact',
      );
      return info.isEmpty ? null : info;
    } catch (_) {
      return null;
    }
  }

  static Future<String?> _findAapt() async {
    // dump badging 以经典 aapt 为准；aapt2 命令不完全兼容。
    for (final name in ['aapt']) {
      final which = await Process.run(
        Platform.isWindows ? 'where' : 'which',
        [name],
      );
      if (which.exitCode == 0) {
        final path = '${which.stdout}'.trim().split(RegExp(r'\r?\n')).first;
        if (path.isNotEmpty) return path;
      }
    }
    final sdk = Platform.environment['ANDROID_HOME'] ??
        Platform.environment['ANDROID_SDK_ROOT'];
    if (sdk == null || sdk.isEmpty) return null;
    final buildTools = Directory('$sdk/build-tools');
    if (!await buildTools.exists()) return null;
    final versions =
        await buildTools.list().where((e) => e is Directory).toList();
    versions.sort((a, b) => b.path.compareTo(a.path));
    for (final dir in versions) {
      final name = Platform.isWindows ? 'aapt.exe' : 'aapt';
      final file = File('${dir.path}/$name');
      if (await file.exists()) return file.path;
    }
    return null;
  }

  static String? _pick(Map raw, List<String> keys) {
    for (final key in keys) {
      final value = raw[key];
      if (value == null) continue;
      final text = value.toString().trim();
      if (text.isNotEmpty && text != 'null') return text;
    }
    return null;
  }

  static String? _nonEmpty(String? value) {
    final text = value?.trim();
    if (text == null || text.isEmpty) return null;
    return text;
  }

  static String? _shortCommit(String? commit) {
    final text = commit?.trim() ?? '';
    if (text.isEmpty) return null;
    return text.length <= 8 ? text : text.substring(0, 8);
  }

  /// `yyMMddHHmm` 或 `yyyyMMddHHmm` → 可读本地时间。
  static String? _formatCompactStamp(String raw) {
    final text = raw.trim();
    if (text.length == 10) {
      final yy = int.tryParse(text.substring(0, 2));
      final mo = int.tryParse(text.substring(2, 4));
      final dd = int.tryParse(text.substring(4, 6));
      final hh = int.tryParse(text.substring(6, 8));
      final mi = int.tryParse(text.substring(8, 10));
      if ([yy, mo, dd, hh, mi].contains(null)) return null;
      final year = 2000 + yy!;
      return '$year-'
          '${mo!.toString().padLeft(2, '0')}-'
          '${dd!.toString().padLeft(2, '0')} '
          '${hh!.toString().padLeft(2, '0')}:'
          '${mi!.toString().padLeft(2, '0')}';
    }
    if (text.length == 12) {
      final y = text.substring(0, 4);
      final mo = text.substring(4, 6);
      final dd = text.substring(6, 8);
      final hh = text.substring(8, 10);
      final mi = text.substring(10, 12);
      return '$y-$mo-$dd $hh:$mi';
    }
    return null;
  }

  static String? _formatIsoStamp(String? raw) {
    final text = raw?.trim() ?? '';
    if (text.isEmpty) return null;
    final parsed = DateTime.tryParse(text);
    if (parsed == null) return null;
    final local = parsed.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }
}

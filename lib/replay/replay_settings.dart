import 'dart:convert';
import 'dart:io';

import '../core/app_support_paths.dart';

/// 接口重放用的一个环境：按请求域名匹配，提供该环境的 App 签名密钥。
class ReplayEnv {
  const ReplayEnv({
    required this.name,
    this.hosts = const [],
    this.secret = '',
    this.production = false,
  });

  final String name;

  /// 域名列表，支持 `*.example.com` 通配；端口忽略。
  final List<String> hosts;
  final String secret;

  /// 生产环境：批量或非 GET 请求需要二次确认。
  final bool production;

  bool get hasSecret => secret.isNotEmpty;

  bool matches(String host) {
    final h = _cleanHost(host);
    if (h.isEmpty) return false;
    for (final raw in hosts) {
      final p = _cleanHost(raw);
      if (p.isEmpty) continue;
      if (p.startsWith('*.')) {
        final suffix = p.substring(1);
        if (h.endsWith(suffix) || h == p.substring(2)) return true;
      } else if (h == p) {
        return true;
      }
    }
    return false;
  }

  static String _cleanHost(String raw) {
    var s = raw.trim().toLowerCase();
    if (s.startsWith('[') && s.endsWith(']')) s = s.substring(1, s.length - 1);
    return s;
  }

  ReplayEnv copyWith({
    String? name,
    List<String>? hosts,
    String? secret,
    bool? production,
  }) => ReplayEnv(
    name: name ?? this.name,
    hosts: hosts ?? this.hosts,
    secret: secret ?? this.secret,
    production: production ?? this.production,
  );

  Map<String, dynamic> toJson() => {
    'name': name,
    'hosts': hosts,
    'secret': secret,
    'production': production,
  };

  /// 给网页看的信息，不含密钥。
  Map<String, dynamic> toPublicJson() => {
    'name': name,
    'hosts': hosts,
    'hasSecret': hasSecret,
    'production': production,
  };

  static ReplayEnv fromJson(Map<dynamic, dynamic> json) => ReplayEnv(
    name: json['name']?.toString() ?? '',
    hosts: [
      for (final h in (json['hosts'] as List? ?? const [])) h.toString(),
    ],
    secret: json['secret']?.toString() ?? '',
    production: json['production'] == true,
  );
}

class ReplaySettings {
  const ReplaySettings(this.envs);

  final List<ReplayEnv> envs;

  /// 预置 App 的固定域名；本地 / 联调环境域名因人而异，留空让用户填写。
  static const defaults = ReplaySettings([
    ReplayEnv(name: 'prod', hosts: ['hub.biqu3d.com'], production: true),
    ReplayEnv(name: 'preprod', hosts: ['preprod.bq3d.com']),
    ReplayEnv(name: 'dev_expo', hosts: ['expo.bq3d.com']),
    ReplayEnv(name: 'dev_local'),
    ReplayEnv(name: 'local'),
  ]);

  ReplayEnv? matchHost(String host) {
    for (final env in envs) {
      if (env.matches(host)) return env;
    }
    return null;
  }

  Map<String, dynamic> toJson() => {
    'version': 1,
    'envs': [for (final e in envs) e.toJson()],
  };

  static ReplaySettings fromJson(Map<dynamic, dynamic> json) {
    final list = json['envs'];
    if (list is! List) return defaults;
    return ReplaySettings([
      for (final e in list)
        if (e is Map) ReplayEnv.fromJson(e),
    ]);
  }
}

/// 设置保存在本机应用数据目录，不进仓库、不随日志分享。
class ReplaySettingsStore {
  ReplaySettingsStore({File? file})
    : file = file ?? AppSupportPaths.file('replay_settings.json');

  final File file;

  Future<ReplaySettings> load() async {
    try {
      if (!await file.exists()) return ReplaySettings.defaults;
      final data = jsonDecode(await file.readAsString());
      if (data is Map) return ReplaySettings.fromJson(data);
    } catch (_) {}
    return ReplaySettings.defaults;
  }

  Future<void> save(ReplaySettings settings) async {
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(
      const JsonEncoder.withIndent('  ').convert(settings.toJson()),
    );
    await tmp.rename(file.path);
  }
}

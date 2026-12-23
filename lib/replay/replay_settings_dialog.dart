import 'package:flutter/material.dart';

import 'replay_settings.dart';

/// 设置 → 接口重放签名：按环境填写 App 签名密钥与域名，只保存在本机。
Future<void> showReplaySettingsDialog({
  required BuildContext context,
  required void Function(String message) onNotify,
  VoidCallback? onSaved,
  ReplaySettingsStore? store,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => _ReplaySettingsDialog(
      store: store ?? ReplaySettingsStore(),
      onNotify: onNotify,
      onSaved: onSaved,
    ),
  );
}

class _EnvDraft {
  _EnvDraft(ReplayEnv env)
    : name = TextEditingController(text: env.name),
      hosts = TextEditingController(text: env.hosts.join(', ')),
      secret = TextEditingController(text: env.secret),
      production = env.production;

  final TextEditingController name;
  final TextEditingController hosts;
  final TextEditingController secret;
  bool production;
  bool reveal = false;

  ReplayEnv toEnv() => ReplayEnv(
    name: name.text.trim(),
    hosts: [
      for (final h in hosts.text.split(RegExp(r'[,，\s]+')))
        if (h.trim().isNotEmpty) _hostOnly(h.trim()),
    ],
    secret: secret.text.trim(),
    production: production,
  );

  /// 允许直接粘贴完整地址，只保留域名。
  static String _hostOnly(String text) {
    var s = text.trim();
    final scheme = s.indexOf('://');
    if (scheme >= 0) s = s.substring(scheme + 3);
    if (s.startsWith('*.')) {
      final rest = s.substring(2).split('/').first.split(':').first;
      return rest.isEmpty ? '' : '*.$rest';
    }
    final uri = Uri.tryParse('http://$s');
    return (uri?.host.isNotEmpty ?? false) ? uri!.host : s;
  }

  void dispose() {
    name.dispose();
    hosts.dispose();
    secret.dispose();
  }
}

class _ReplaySettingsDialog extends StatefulWidget {
  const _ReplaySettingsDialog({
    required this.store,
    required this.onNotify,
    this.onSaved,
  });

  final ReplaySettingsStore store;
  final void Function(String message) onNotify;
  final VoidCallback? onSaved;

  @override
  State<_ReplaySettingsDialog> createState() => _ReplaySettingsDialogState();
}

class _ReplaySettingsDialogState extends State<_ReplaySettingsDialog> {
  final ScrollController _scroll = ScrollController();
  List<_EnvDraft> _envs = [];
  bool _loading = true;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    widget.store.load().then((s) {
      if (!mounted) return;
      setState(() {
        _envs = [for (final e in s.envs) _EnvDraft(e)];
        _loading = false;
      });
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    for (final e in _envs) {
      e.dispose();
    }
    super.dispose();
  }

  void _restoreDefaults() {
    final existing = {for (final d in _envs) d.name.text.trim(): d};
    var changed = false;
    setState(() {
      final defaults = ReplaySettings.defaults.envs;
      final defaultNames = {for (final d in defaults) d.name};
      final merged = <_EnvDraft>[];
      for (final def in defaults) {
        final cur = existing[def.name];
        if (cur == null) {
          merged.add(_EnvDraft(def));
          changed = true;
        } else {
          if (cur.hosts.text.trim().isEmpty && def.hosts.isNotEmpty) {
            cur.hosts.text = def.hosts.join(', ');
            changed = true;
          }
          merged.add(cur);
        }
      }
      for (final d in _envs) {
        if (!defaultNames.contains(d.name.text.trim())) {
          merged.add(d);
        }
      }
      _envs = merged;
    });
    widget.onNotify(changed ? '已补全默认环境（已填密钥保留）' : '默认环境都在，无需补全');
  }

  Future<void> _save() async {
    final envs = [for (final d in _envs) d.toEnv()];
    final names = <String>{};
    for (final e in envs) {
      if (e.name.isEmpty) {
        widget.onNotify('环境名不能为空');
        return;
      }
      if (!names.add(e.name)) {
        widget.onNotify('环境名重复：${e.name}');
        return;
      }
    }
    setState(() => _saving = true);
    try {
      await widget.store.save(ReplaySettings(envs));
      widget.onSaved?.call();
      widget.onNotify('接口重放签名设置已保存');
      if (mounted) Navigator.pop(context);
    } catch (error) {
      widget.onNotify('保存失败：$error');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _envCard(_EnvDraft d, ColorScheme scheme) {
    return Container(
      key: ObjectKey(d),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
      decoration: BoxDecoration(
        border: Border.all(color: scheme.outline.withValues(alpha: 0.4)),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        children: [
          Row(
            children: [
              SizedBox(
                width: 150,
                child: TextField(
                  controller: d.name,
                  decoration: const InputDecoration(
                    isDense: true,
                    labelText: '环境名',
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: TextField(
                  controller: d.hosts,
                  decoration: const InputDecoration(
                    isDense: true,
                    labelText: '域名（逗号分隔，支持 *.example.com）',
                  ),
                ),
              ),
              IconButton(
                tooltip: '删除该环境',
                icon: const Icon(Icons.delete_outline, size: 18),
                onPressed: () {
                  setState(() => _envs.remove(d));
                  WidgetsBinding.instance.addPostFrameCallback(
                    (_) => d.dispose(),
                  );
                },
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: d.secret,
                  obscureText: !d.reveal,
                  decoration: InputDecoration(
                    isDense: true,
                    labelText: '签名密钥（X-Sign 的 HMAC 密钥）',
                    suffixIcon: IconButton(
                      tooltip: d.reveal ? '隐藏' : '显示',
                      icon: Icon(
                        d.reveal ? Icons.visibility_off : Icons.visibility,
                        size: 18,
                      ),
                      onPressed: () => setState(() => d.reveal = !d.reveal),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Tooltip(
                message: '生产环境：非 GET 请求或批量发送前需要二次确认',
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Checkbox(
                      value: d.production,
                      onChanged: (v) =>
                          setState(() => d.production = v ?? false),
                    ),
                    const Text('生产环境', style: TextStyle(fontSize: 13)),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final maxH = (MediaQuery.sizeOf(context).height - 220).clamp(200.0, 480.0);
    return AlertDialog(
      title: const Text('接口重放签名', style: TextStyle(fontSize: 16)),
      content: SizedBox(
        width: 620,
        height: maxH,
        child: _loading
            ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
            : ListView(
                controller: _scroll,
                children: [
                  Text(
                    '日志页「重写请求」按请求域名匹配环境，用该环境的密钥按 App 算法重新生成 '
                    'X-Request-ID、X-Timestamp、X-Sign。密钥只保存在本机：\n'
                    '${widget.store.file.path}',
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurface.withValues(alpha: 0.7),
                    ),
                  ),
                  const SizedBox(height: 12),
                  for (final d in _envs) _envCard(d, scheme),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton.icon(
                      onPressed: () {
                        setState(
                          () => _envs.add(_EnvDraft(const ReplayEnv(name: ''))),
                        );
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          if (_scroll.hasClients) {
                            _scroll.animateTo(
                              _scroll.position.maxScrollExtent,
                              duration: const Duration(milliseconds: 180),
                              curve: Curves.easeOut,
                            );
                          }
                        });
                      },
                      icon: const Icon(Icons.add, size: 16),
                      label: const Text('添加环境'),
                    ),
                  ),
                ],
              ),
      ),
      actions: [
        TextButton(
          onPressed: _loading || _saving ? null : _restoreDefaults,
          child: const Text('补全默认环境'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _loading || _saving ? null : _save,
          child: const Text('保存'),
        ),
      ],
    );
  }
}

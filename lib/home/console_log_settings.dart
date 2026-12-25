import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/logging/console_log.dart';
import '../core/logging/console_log_store.dart';
import '../replay/replay_settings_dialog.dart';
import '../ui/shell_theme.dart';

/// 设置对话框：主题色 + 控制台自检日志历史。
Future<void> showConsoleSettingsDialog({
  required BuildContext context,
  required Color accent,
  required ValueChanged<Color> onAccentChanged,
  required Future<void> Function(String name, String text) openLogText,
  required void Function(String message) onNotify,
  VoidCallback? onReplayConfigSaved,
}) {
  return showDialog<void>(
    context: context,
    builder: (ctx) => _ConsoleSettingsDialog(
      accent: accent,
      onAccentChanged: onAccentChanged,
      openLogText: openLogText,
      onNotify: onNotify,
      onReplayConfigSaved: onReplayConfigSaved,
    ),
  );
}

class _ConsoleSettingsDialog extends StatefulWidget {
  const _ConsoleSettingsDialog({
    required this.accent,
    required this.onAccentChanged,
    required this.openLogText,
    required this.onNotify,
    this.onReplayConfigSaved,
  });

  final Color accent;
  final ValueChanged<Color> onAccentChanged;
  final Future<void> Function(String name, String text) openLogText;
  final void Function(String message) onNotify;
  final VoidCallback? onReplayConfigSaved;

  @override
  State<_ConsoleSettingsDialog> createState() => _ConsoleSettingsDialogState();
}

class _ConsoleSettingsDialogState extends State<_ConsoleSettingsDialog> {
  List<ConsoleLogSessionInfo> _sessions = const [];
  bool _loading = true;
  String? _busyPath;
  late Color _accent = widget.accent;
  final _customHex = TextEditingController();
  late final TextEditingController _hexCtrl = TextEditingController(
    text: ThemeStore.hex(widget.accent),
  );

  @override
  void didUpdateWidget(covariant _ConsoleSettingsDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.accent.toARGB32() != widget.accent.toARGB32() &&
        widget.accent.toARGB32() != _accent.toARGB32()) {
      _accent = widget.accent;
      _hexCtrl.text = ThemeStore.hex(widget.accent);
    }
  }

  @override
  void dispose() {
    _customHex.dispose();
    _hexCtrl.dispose();
    super.dispose();
  }

  void _applyAccent(Color color) {
    setState(() {
      _accent = color;
      _hexCtrl.text = ThemeStore.hex(color);
    });
    widget.onAccentChanged(color);
  }

  Future<void> _pickCustomColor() async {
    var draft = _accent;
    _customHex.text = ThemeStore.hex(draft);
    String? validationError;
    final picked = await showDialog<Color>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setLocal) {
            void sync(Color next) {
              setLocal(() {
                draft = next;
                validationError = null;
                _customHex.text = ThemeStore.hex(next);
              });
            }

            final hsl = HSLColor.fromColor(draft);
            return AlertDialog(
              scrollable: true,
              title: const Text('自定义主题色', style: TextStyle(fontSize: 15)),
              content: SizedBox(
                width: 360,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Center(
                      child: Container(
                        width: 56,
                        height: 56,
                        decoration: BoxDecoration(
                          color: draft,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: Theme.of(ctx).colorScheme.outline,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    Text('色相', style: Theme.of(ctx).textTheme.labelMedium),
                    Slider(
                      value: hsl.hue,
                      max: 360,
                      onChanged: (v) => sync(hsl.withHue(v).toColor()),
                    ),
                    Text('饱和度', style: Theme.of(ctx).textTheme.labelMedium),
                    Slider(
                      value: hsl.saturation,
                      onChanged: (v) => sync(hsl.withSaturation(v).toColor()),
                    ),
                    Text('亮度', style: Theme.of(ctx).textTheme.labelMedium),
                    Slider(
                      value: hsl.lightness.clamp(0.18, 0.72),
                      min: 0.18,
                      max: 0.72,
                      onChanged: (v) => sync(hsl.withLightness(v).toColor()),
                    ),
                    const SizedBox(height: 6),
                    TextField(
                      controller: _customHex,
                      onChanged: (_) {
                        if (validationError != null) {
                          setLocal(() => validationError = null);
                        }
                      },
                      decoration: InputDecoration(
                        errorText: validationError,
                        labelText: '十六进制颜色',
                        hintText: '#2F7CF6',
                        isDense: true,
                      ),
                      onSubmitted: (raw) {
                        final parsed = ThemeStore.parseHex(raw);
                        if (parsed == null) {
                          setLocal(() => validationError = '颜色格式无效，例如 #2F7CF6');
                        } else {
                          sync(parsed);
                        }
                      },
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: () {
                    final parsed = ThemeStore.parseHex(_customHex.text);
                    if (parsed == null) {
                      setLocal(() => validationError = '颜色格式无效，例如 #2F7CF6');
                      return;
                    }
                    Navigator.pop(ctx, parsed);
                  },
                  child: const Text('应用'),
                ),
              ],
            );
          },
        );
      },
    );
    if (mounted && picked != null) _applyAccent(picked);
  }

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    if (!mounted) return;
    setState(() => _loading = true);
    try {
      final items = await ConsoleLog.store.listSessions();
      if (mounted) setState(() => _sessions = items);
    } catch (error) {
      if (mounted) widget.onNotify('读取控制台日志失败：$error');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  String _formatTime(DateTime t) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)} '
        '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  }

  Future<void> _open(ConsoleLogSessionInfo item) async {
    setState(() => _busyPath = item.file.path);
    try {
      final text = await item.file.readAsString();
      if (!mounted) return;
      await widget.openLogText('控制台 · ${item.name}', text);
      if (mounted) Navigator.of(context).pop();
      widget.onNotify('已在日志分析器中打开：${item.name}');
      ConsoleLog.i('settings', '打开控制台日志', data: item.name);
    } catch (error) {
      widget.onNotify('打开失败：$error');
      ConsoleLog.e('settings', '打开控制台日志失败', data: error);
    } finally {
      if (mounted) setState(() => _busyPath = null);
    }
  }

  Future<void> _reveal(ConsoleLogSessionInfo item) async {
    try {
      if (Platform.isMacOS) {
        await Process.run('open', ['-R', item.file.path]);
      } else if (Platform.isWindows) {
        await Process.run('explorer', ['/select,', item.file.path]);
      } else {
        await Process.run('xdg-open', [item.file.parent.path]);
      }
    } catch (error) {
      widget.onNotify('无法打开所在目录：$error');
    }
  }

  Future<void> _copyPath(ConsoleLogSessionInfo item) async {
    try {
      await Clipboard.setData(ClipboardData(text: item.file.path));
      widget.onNotify('已复制路径');
    } catch (error) {
      widget.onNotify('复制路径失败：$error');
    }
  }

  Future<void> _delete(ConsoleLogSessionInfo item) async {
    if (item.isCurrent) {
      widget.onNotify('当前会话正在写入，不能删除');
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('删除控制台日志'),
        content: Text('确定删除 ${item.name}？此操作不可恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await ConsoleLog.store.deleteSession(item.file);
      ConsoleLog.i('settings', '删除控制台日志', data: item.name);
      await _reload();
      widget.onNotify('已删除 ${item.name}');
    } catch (error) {
      widget.onNotify('删除失败：$error');
    }
  }

  Future<void> _clearOthers() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('清空历史控制台日志'),
        content: const Text('将删除除当前会话外的全部控制台日志。手机 App 日志不受影响。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      final n = await ConsoleLog.store.deleteAllExceptCurrent();
      ConsoleLog.i('settings', '清空历史控制台日志', data: 'removed=$n');
      await _reload();
      widget.onNotify(n == 0 ? '没有可清空的历史会话' : '已删除 $n 份历史会话');
    } catch (error) {
      widget.onNotify('清空失败：$error');
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dir = ConsoleLog.store.root.path;
    final preferences = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '主题色',
          style: Theme.of(
            context,
          ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 4),
        Text(
          '所有页面共用主题色，支持自定义 HEX 色值。',
          style: TextStyle(
            fontSize: 12,
            color: scheme.onSurface.withValues(alpha: 0.7),
          ),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            for (final color in ThemeStore.presetAccents)
              Tooltip(
                message: ThemeStore.hex(color),
                child: InkWell(
                  onTap: () => _applyAccent(color),
                  borderRadius: BorderRadius.circular(18),
                  child: Container(
                    width: 28,
                    height: 28,
                    decoration: BoxDecoration(
                      color: color,
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: color.toARGB32() == _accent.toARGB32()
                            ? scheme.onSurface
                            : scheme.outline.withValues(alpha: 0.45),
                        width: color.toARGB32() == _accent.toARGB32() ? 2.4 : 1,
                      ),
                    ),
                  ),
                ),
              ),
            OutlinedButton.icon(
              onPressed: _pickCustomColor,
              icon: const Icon(Icons.colorize, size: 16),
              label: const Text('自定义'),
            ),
            SizedBox(
              width: 108,
              child: TextField(
                controller: _hexCtrl,
                decoration: const InputDecoration(
                  isDense: true,
                  labelText: 'HEX',
                  contentPadding: EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 10,
                  ),
                ),
                onSubmitted: (raw) {
                  final parsed = ThemeStore.parseHex(raw);
                  if (parsed != null) {
                    _applyAccent(parsed);
                  } else {
                    widget.onNotify('颜色格式无效，请使用如 #2F7CF6');
                    _hexCtrl.text = ThemeStore.hex(_accent);
                  }
                },
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        Text(
          '接口重放签名',
          style: Theme.of(
            context,
          ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 4),
        Row(
          children: [
            Expanded(
              child: Text(
                '日志页「重写请求」按域名匹配环境并用对应密钥重新签名，密钥只保存在本机。',
                style: TextStyle(
                  fontSize: 12,
                  color: scheme.onSurface.withValues(alpha: 0.7),
                ),
              ),
            ),
            const SizedBox(width: 8),
            OutlinedButton.icon(
              onPressed: () => showReplaySettingsDialog(
                context: context,
                onNotify: widget.onNotify,
                onSaved: widget.onReplayConfigSaved,
              ),
              icon: const Icon(Icons.key, size: 16),
              label: const Text('配置环境与密钥'),
            ),
          ],
        ),
        const SizedBox(height: 16),
        Text(
          '控制台日志',
          style: Theme.of(
            context,
          ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 4),
        Text(
          '仅记录本桌面应用运行信息，与手机推送日志、已接收共享日志分开存放。',
          style: TextStyle(
            fontSize: 12,
            color: scheme.onSurface.withValues(alpha: 0.7),
          ),
        ),
        const SizedBox(height: 4),
        SelectableText(
          dir,
          style: TextStyle(
            fontSize: 11,
            color: scheme.onSurfaceVariant,
            fontFamily: 'monospace',
          ),
        ),
        const SizedBox(height: 10),
      ],
    );
    final maxH = (MediaQuery.sizeOf(context).height - 220).clamp(220.0, 520.0);
    return AlertDialog(
      title: const Text('设置', style: TextStyle(fontSize: 16)),
      content: SizedBox(
        width: 560,
        height: maxH,
        child: ListView.separated(
          itemCount: _loading || _sessions.isEmpty ? 2 : _sessions.length + 1,
          separatorBuilder: (_, _) =>
              Divider(height: 1, color: scheme.outline.withValues(alpha: 0.35)),
          itemBuilder: (_, index) {
            if (index == 0) return preferences;
            if (_loading || _sessions.isEmpty) {
              return Padding(
                padding: const EdgeInsets.all(24),
                child: Center(
                  child: _loading
                      ? const CircularProgressIndicator(strokeWidth: 2)
                      : const Text('暂无控制台日志'),
                ),
              );
            }
            final i = index - 1;
            final item = _sessions[i];
            final busy = _busyPath == item.file.path;
            return ListTile(
              dense: true,
              title: Text(item.name, style: const TextStyle(fontSize: 13)),
              subtitle: Text(
                '${_formatTime(item.modified)} · ${_formatBytes(item.bytes)}'
                '${item.isCurrent ? ' · 当前会话' : ''}',
                style: const TextStyle(fontSize: 11),
              ),
              trailing: busy
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          tooltip: '在分析器中打开',
                          icon: const Icon(Icons.open_in_new, size: 18),
                          onPressed: _busyPath == null
                              ? () => _open(item)
                              : null,
                        ),
                        IconButton(
                          tooltip: '显示文件',
                          icon: const Icon(Icons.folder_open, size: 18),
                          onPressed: () => _reveal(item),
                        ),
                        IconButton(
                          tooltip: '复制路径',
                          icon: const Icon(Icons.copy, size: 18),
                          onPressed: () => _copyPath(item),
                        ),
                        IconButton(
                          tooltip: item.isCurrent ? '当前会话不可删' : '删除',
                          icon: const Icon(Icons.delete_outline, size: 18),
                          onPressed: item.isCurrent || _busyPath != null
                              ? null
                              : () => _delete(item),
                        ),
                      ],
                    ),
            );
          },
        ),
      ),
      actions: [
        TextButton(
          onPressed:
              _loading ||
                  _busyPath != null ||
                  !_sessions.any((s) => !s.isCurrent)
              ? null
              : _clearOthers,
          child: const Text('清空历史'),
        ),
        TextButton(
          onPressed: _loading ? null : _reload,
          child: const Text('刷新'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}

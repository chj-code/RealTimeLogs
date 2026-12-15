import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../relay/relay_server.dart';
import 'storage_key_descriptions.dart';

/// 从当前连接的手机读取 App 键值；不在桌面端持久化内容。
class DevicePreferencesDialog extends StatefulWidget {
  const DevicePreferencesDialog({
    super.key,
    required this.server,
    required this.device,
    required this.onNotify,
  });

  final RelayServer server;
  final ConnectedDevice device;
  final void Function(String message) onNotify;

  @override
  State<DevicePreferencesDialog> createState() =>
      _DevicePreferencesDialogState();
}

class _DevicePreferencesDialogState extends State<DevicePreferencesDialog> {
  Map<String, Object?> _values = {};
  bool _loading = true;
  String? _busyKey;
  bool _deleting = false;
  String? _error;
  String? _success;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final values = await widget.server.listDevicePreferences(
        widget.device.connectionId,
      );
      if (mounted) setState(() => _values = values);
    } catch (error) {
      if (mounted) setState(() => _error = '读取失败：$error');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _delete(String key) async {
    if (_busyKey != null || _loading) return;
    setState(() => _busyKey = key);
    try {
      final scheme = Theme.of(context).colorScheme;
      final confirmed = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => AlertDialog(
          constraints: const BoxConstraints(maxWidth: 420),
          title: const Text('确认删除 App 键值？'),
          content: SizedBox(
            width: 360,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '设备：${widget.device.displayName}',
                  style: TextStyle(
                    fontSize: 13,
                    color: scheme.onSurface.withValues(alpha: 0.75),
                  ),
                ),
                const SizedBox(height: 10),
                SelectableText(
                  key,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    fontFamily: 'Menlo',
                    color: scheme.primary,
                    height: 1.35,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  storageKeyDescription(key),
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.4,
                    color: scheme.onSurface.withValues(alpha: 0.7),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  '确认后立即删除手机上的该变量，无法撤销，可能影响登录或功能设置。'
                  '已缓存到内存的值可能需要重新进入页面或重启 App 后生效。',
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.45,
                    color: scheme.onSurface.withValues(alpha: 0.78),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('确认删除'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
      setState(() {
        _error = null;
        _success = null;
        _deleting = true;
      });
      final deleted = await widget.server.deleteDevicePreference(
        widget.device.connectionId,
        key,
      );
      if (!mounted) return;
      if (!deleted) {
        setState(() => _error = '删除失败：手机未确认键值删除成功');
        return;
      }
      setState(() {
        _values.remove(key);
        _success = '已从手机删除：$key';
      });
      widget.onNotify('已从手机删除：$key');
      await _refresh();
    } on TimeoutException {
      if (mounted) setState(() => _error = '等待删除结果超时，结果尚未确认，请刷新后核对');
    } catch (error) {
      if (mounted) setState(() => _error = '未能确认删除结果：$error，请刷新后核对');
    } finally {
      if (mounted) {
        setState(() {
          _busyKey = null;
          _deleting = false;
        });
      }
    }
  }

  String _displayValue(Object? value) {
    if (value is String) {
      try {
        final decoded = jsonDecode(value);
        if (decoded is Map || decoded is List) {
          return const JsonEncoder.withIndent('  ').convert(decoded);
        }
      } on FormatException {
        // 普通文本保留原样。
      }
      return value.isEmpty ? '""' : value;
    }
    return const JsonEncoder.withIndent('  ').convert(value);
  }

  Widget _sectionLabel(String text, ColorScheme scheme) {
    return Text(
      text,
      style: TextStyle(
        fontSize: 11.5,
        fontWeight: FontWeight.w600,
        color: scheme.onSurface.withValues(alpha: 0.55),
        letterSpacing: 0.2,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final keys =
        _values.keys
            .where(
              (key) =>
                  key.toLowerCase().contains(_query) ||
                  storageKeyDescription(key).toLowerCase().contains(_query),
            )
            .toList()
          ..sort();
    final busy = _busyKey != null;
    return PopScope(
      canPop: !busy,
      child: AlertDialog(
        title: Text('App键值 · ${widget.device.displayName}'),
        content: SizedBox(
          width: 720,
          height: 560,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '读取手机 App 本地持久化键值（如 SharedPreferences）。'
                '展开条目可查看键的作用说明与当前值；删除会直接改手机数据。',
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.45,
                  color: scheme.onSurface.withValues(alpha: 0.72),
                ),
              ),
              const SizedBox(height: 12),
              const Divider(height: 1),
              const SizedBox(height: 12),
              TextField(
                decoration: const InputDecoration(
                  labelText: '搜索键名或作用说明',
                  prefixIcon: Icon(Icons.search),
                  isDense: true,
                ),
                onChanged: (value) =>
                    setState(() => _query = value.trim().toLowerCase()),
              ),
              const SizedBox(height: 10),
              Text(
                '共 ${_values.length} 项 · 当前显示 ${keys.length} 项',
                style: TextStyle(
                  fontSize: 12,
                  color: scheme.onSurface.withValues(alpha: 0.6),
                ),
              ),
              if (_loading) ...[
                const SizedBox(height: 8),
                const LinearProgressIndicator(),
              ],
              if (_error != null) ...[
                const SizedBox(height: 8),
                SelectableText(_error!, style: TextStyle(color: scheme.error)),
              ],
              if (_success != null) ...[
                const SizedBox(height: 8),
                SelectableText(
                  _success!,
                  style: TextStyle(color: scheme.primary),
                ),
              ],
              const SizedBox(height: 12),
              const Divider(height: 1),
              Expanded(
                child: keys.isEmpty && !_loading
                    ? const Center(child: Text('暂无键值或匹配结果'))
                    : ListView.separated(
                        itemCount: keys.length,
                        separatorBuilder: (_, _) => Divider(
                          height: 1,
                          color: scheme.outlineVariant.withValues(alpha: 0.55),
                        ),
                        itemBuilder: (context, index) {
                          final key = keys[index];
                          final value = _values[key];
                          final desc = storageKeyDescription(key);
                          return Theme(
                            data: Theme.of(context).copyWith(
                              dividerColor: Colors.transparent,
                            ),
                            child: ExpansionTile(
                              key: ValueKey(key),
                              tilePadding: const EdgeInsets.symmetric(
                                horizontal: 4,
                                vertical: 2,
                              ),
                              childrenPadding: EdgeInsets.zero,
                              title: Text(
                                key,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w700,
                                  fontFamily: 'Menlo',
                                  color: scheme.primary,
                                  height: 1.3,
                                ),
                              ),
                              subtitle: Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: Text(
                                  desc,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    height: 1.35,
                                    color: scheme.onSurface.withValues(
                                      alpha: 0.68,
                                    ),
                                  ),
                                ),
                              ),
                              trailing: IconButton(
                                tooltip: '删除 $key',
                                onPressed: busy || _loading
                                    ? null
                                    : () => _delete(key),
                                icon: _busyKey == key && _deleting
                                    ? const SizedBox(
                                        width: 18,
                                        height: 18,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      )
                                    : Icon(
                                        Icons.delete_outline,
                                        color: scheme.error,
                                      ),
                              ),
                              children: [
                                Container(
                                  width: double.infinity,
                                  margin: const EdgeInsets.fromLTRB(4, 0, 4, 12),
                                  padding: const EdgeInsets.all(12),
                                  decoration: BoxDecoration(
                                    color: scheme.surfaceContainerHighest
                                        .withValues(alpha: 0.45),
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(
                                      color: scheme.outlineVariant.withValues(
                                        alpha: 0.5,
                                      ),
                                    ),
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      _sectionLabel('作用说明', scheme),
                                      const SizedBox(height: 4),
                                      SelectableText(
                                        desc,
                                        style: const TextStyle(
                                          fontSize: 13,
                                          height: 1.45,
                                        ),
                                      ),
                                      const SizedBox(height: 12),
                                      Divider(
                                        height: 1,
                                        color: scheme.outlineVariant.withValues(
                                          alpha: 0.55,
                                        ),
                                      ),
                                      const SizedBox(height: 12),
                                      _sectionLabel(
                                        '类型 · ${value.runtimeType}',
                                        scheme,
                                      ),
                                      const SizedBox(height: 10),
                                      _sectionLabel('当前值', scheme),
                                      const SizedBox(height: 4),
                                      SelectableText(
                                        _displayValue(value),
                                        style: const TextStyle(
                                          fontSize: 12.5,
                                          height: 1.45,
                                          fontFamily: 'Menlo',
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: busy || _loading ? null : _refresh,
            child: const Text('刷新'),
          ),
          TextButton(
            onPressed: busy ? null : () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }
}

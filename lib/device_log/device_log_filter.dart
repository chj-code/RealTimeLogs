import 'dart:convert';

import 'device_log_service.dart';

/// 实时显示、暂停快照和按筛选导出共用同一组条件。
class DeviceLogFilter {
  const DeviceLogFilter({
    this.level = 'all',
    this.tag,
    this.keyword = '',
    this.exclude = '',
  });

  final String level;

  /// null 匹配全部模块，空字符串只匹配没有标签的行。
  final String? tag;
  final String keyword;
  final String exclude;

  String get key => jsonEncode([level, tag, keyword, exclude]);

  List<DeviceLogFrame> apply(List<DeviceLogFrame> source) {
    final include = keyword.trim().toLowerCase();
    final blocked = exclude
        .toLowerCase()
        .split('|')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (level == 'all' && tag == null && include.isEmpty && blocked.isEmpty) {
      return source;
    }
    return source.where((frame) {
      if (level != 'all' && frame.level != level) return false;
      if (tag != null && frame.tag != tag) return false;
      if (include.isEmpty && blocked.isEmpty) return true;
      final raw = frame.raw.toLowerCase();
      final text = frame.text.toLowerCase();
      final module = frame.tag.toLowerCase();
      bool contains(String word) =>
          raw.contains(word) || text.contains(word) || module.contains(word);
      return (include.isEmpty || contains(include)) && !blocked.any(contains);
    }).toList();
  }
}

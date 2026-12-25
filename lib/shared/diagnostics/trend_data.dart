import 'ui/net_ui.dart';

/// 同轮并行目标共用采样时间。scope 隔离不同请求跳和整轮指标。
class TrendPoint {
  TrendPoint(
    this.time,
    this.series,
    this.values, {
    this.scope = '',
    this.failed = false,
    this.aligned = false,
    this.status = '',
  });
  final DateTime time;
  final String series, scope, status;
  final bool failed;

  /// 同轮多 IP 对比中，某地址未被采样时也要断线。
  final bool aligned;
  final Map<String, TimingValue> values;

  Map<String, Object> toJson() => {
    'at': time.toUtc().toIso8601String(),
    'series': series,
    'scope': scope,
    'status': status,
    'failed': failed,
    if (aligned) 'aligned': true,
    'values': {
      for (final e in values.entries) e.key: [e.value.kind.name, e.value.ms],
    },
  };

  static TrendPoint parse(Object? raw) {
    if (raw case {
      'at': String at,
      'series': String name,
      'scope': String scope,
      'status': String status,
      'failed': bool failed,
      'values': Map metrics,
    }) {
      final time = DateTime.tryParse(at);
      if (time != null &&
          time.isUtc &&
          time.year >= 1970 &&
          time.year <= 9999 &&
          metrics.length <= 40 &&
          name.length <= 8192 &&
          scope.length <= 8192 &&
          status.length <= 8192) {
        final values = <String, TimingValue>{};
        for (final e in metrics.entries) {
          if (e.key case String label when label.length <= 128) {
            if (e.value case [String type, final ms]) {
              final kind = TimingKind.values.asNameMap()[type];
              if (kind != null &&
                  (ms == null ||
                      (ms is num && ms.isFinite && ms >= 0 && ms <= 1e12))) {
                values[label] = TimingValue(kind, (ms as num?)?.toDouble());
                continue;
              }
            }
          }
          throw const FormatException('耗时字段无效');
        }
        return TrendPoint(
          time.toLocal(),
          name,
          values,
          scope: scope,
          failed: failed,
          aligned: raw['aligned'] == true,
          status: status,
        );
      }
    }
    throw const FormatException('采样点无效');
  }
}

String trendStamp(DateTime t) =>
    t.toLocal().toIso8601String().substring(0, 23).replaceFirst('T', ' ');

String trendCsv(List<TrendPoint> points, String metric) {
  String cell(String v) {
    final safe = RegExp(r'^\s*[=+@-]').hasMatch(v) ? "'$v" : v;
    return '"${safe.replaceAll('"', '""')}"';
  }

  final out = StringBuffer('\uFEFF采样时间(本机),范围,对象,状态,异常,指标,耗时(ms)\r\n');
  for (final p in points) {
    out.write(
      [
        trendStamp(p.time),
        p.scope,
        p.series,
        p.status,
        p.failed ? '是' : '否',
        metric,
      ].map(cell).join(','),
    );
    out.write(',${p.values[metric]?.ms ?? ''}\r\n');
  }
  return out.toString();
}

/// 只对已完成的阶段作判断，缺测不当作 0，状态异常与延迟独立统计。
String trendDiagnosis(List<TrendPoint> points, String metric) {
  if (!points.any((p) => p.values.containsKey(metric))) {
    return '此范围没有该指标，请调整采样对象或时间';
  }
  final errors = points.where((p) => p.failed).length;
  final valid = <double>[];
  final slow = <String, int>{};
  for (final p in points) {
    final value = p.values[metric]?.ms;
    if (value != null) valid.add(value);
    for (final e in p.values.entries) {
      final v = e.value;
      if (v.ms == null ||
          v.ms! <= v.kind.slow ||
          v.kind == TimingKind.total ||
          v.kind == TimingKind.execution ||
          v.kind == TimingKind.ttfb) {
        continue;
      }
      slow[e.key] = (slow[e.key] ?? 0) + 1;
    }
  }
  final worst = slow.entries.fold<MapEntry<String, int>?>(
    null,
    (a, b) => a == null || b.value > a.value ? b : a,
  );
  valid.sort();
  final kind = points
      .firstWhere((p) => p.values.containsKey(metric))
      .values[metric]!
      .kind;
  final delayed = valid.where((v) => v > kind.good).length;
  return [
    '有效 ${valid.length}/${points.length}',
    if (errors > 0) '异常 $errors 次，请核对状态与错误详情',
    if (valid.isEmpty)
      '此范围未测得该阶段，请切换指标或时间范围'
    else ...[
      'P95 ${fmtMs(valid[(valid.length * .95).ceil() - 1])}',
      '峰值 ${fmtMs(valid.last)}',
      if (delayed > 0) '$delayed 次超过 ${kind.good} ms' else '实测耗时在参考范围内',
    ],
    if (worst != null) '优先检查${worst.key}（${worst.value} 次很慢）',
  ].join(' · ');
}

/// 兼容旧版固定列采样表。只读取已知表头和带毫秒单位的值。
List<TrendPoint> legacySamples(String tool, String text) {
  if (tool == 'DNS 查询') {
    final fields = <String, String>{};
    for (final line in text.split('\n')) {
      final i = line.indexOf('    ');
      if (i <= 0) continue;
      fields.putIfAbsent(line.substring(0, i), () => line.substring(i + 4));
    }
    final time = DateTime.tryParse(fields['开始时间'] ?? '');
    final match = RegExp(
      r'^(\d+(?:\.\d+)?) ms$',
    ).firstMatch(fields['耗时'] ?? '');
    if (time == null || match == null || fields['查询目标'] == null) {
      return const [];
    }
    final status = fields['结果'] ?? '';
    final failed = RegExp('超时|失败|已停止').hasMatch(status);
    final ms = double.tryParse(match[1]!);
    if (ms == null || !ms.isFinite) return const [];
    return [
      TrendPoint(
        time,
        "${fields['查询目标']} · ${fields['DNS 服务器']} · ${fields['类型']}",
        {'耗时': TimingValue(TimingKind.dns, failed ? null : ms)},
        failed: failed,
        status: status,
      ),
    ];
  }
  if (!text.contains('\t')) return const [];
  final lines = text.split('\n');
  final header = lines.indexWhere(
    (s) =>
        s.startsWith('序号\t状态\t开始时间\t') ||
        s.startsWith('轮次\t状态\t采样时间\t') ||
        s.startsWith('轮 / 跳\t结果\t请求地址\t'),
  );
  if (header < 0) return const [];
  final keys = lines[header].split('\t');
  const kinds = {
    '往返耗时': TimingKind.rtt,
    '执行耗时': TimingKind.execution,
    'DNS': TimingKind.dns,
    'TCP': TimingKind.rtt,
    'TLS': TimingKind.tls,
    '首字节等待': TimingKind.wait,
    '本跳耗时': TimingKind.total,
    '请求写入': TimingKind.write,
    'TTFB': TimingKind.ttfb,
    '响应头耗时': TimingKind.headers,
    '正文耗时': TimingKind.body,
  };
  final result = <TrendPoint>[];
  for (final line in lines.skip(header + 1).take(6000)) {
    final fields = line.split('\t');
    if (fields.length != keys.length) break;
    final cells = Map.fromIterables(keys, fields);
    final at = DateTime.tryParse(cells['开始时间'] ?? cells['采样时间'] ?? '');
    if (at == null) break;
    final status = fields[1];
    final failed = RegExp(r'失败|超时|丢包|停止|HTTP [45]').hasMatch(status);
    final values = <String, TimingValue>{};
    for (final e in kinds.entries) {
      final v = cells[e.key];
      if (v == null) continue;
      final ms = v.endsWith(' ms')
          ? double.tryParse(v.substring(0, v.length - 3))
          : null;
      values[e.key] = TimingValue(
        e.value,
        ms != null &&
                ms.isFinite &&
                ms >= 0 &&
                !(e.key == '本跳耗时' && RegExp('超时|失败|停止').hasMatch(status))
            ? ms
            : null,
      );
    }
    if (values.isEmpty) continue;
    final host = cells['域名'];
    final name =
        cells['请求地址'] ??
        (host != null && host != '—' ? host : cells['目标 IP']) ??
        cells['地址'] ??
        tool;
    final scope = cells.containsKey('轮 / 跳')
        ? '第 ${fields.first.split(' · ').last} 跳'
        : '';
    result.add(
      TrendPoint(
        at,
        name,
        values,
        scope: scope,
        status: status,
        failed: failed,
      ),
    );
  }
  return result;
}

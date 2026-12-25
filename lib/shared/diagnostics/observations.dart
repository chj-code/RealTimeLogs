import 'dart:math' as math;

/// 一次实际测量。指标名称包含单位，缺测时省略该项。瀑布段为名称、起点和长度（毫秒）。
class Observation {
  const Observation(
    this.at,
    this.source,
    this.status, {
    this.failed = false,
    this.warn = false,
    this.segment = '',
    this.metrics = const {},
    this.facts = const {},
    this.bars = const [],
    this.detail = '',
  });
  final DateTime at;
  final String source, status, detail;
  final bool failed, warn;
  final Map<String, double> metrics;
  final Map<String, String> facts;
  final List<(String, double, double)> bars;
  // 同一对象跨休眠、独立检测轮次时，不能推算未观测期间的中断、恢复或变化。
  final String segment;
  (String, String) get seriesKey => (segment, source);
  bool get skipped => facts['采样状态'] == '已停止' || facts['采样状态'] == '未执行';
  bool get abnormal => !skipped && (failed || warn);
  Observation inSegment(String id) => Observation(
    at,
    source,
    status,
    failed: failed,
    warn: warn,
    segment: '$id/$segment',
    metrics: metrics,
    facts: facts,
    bars: bars,
    detail: detail,
  );
  Map<String, Object> toJson() => {
    'at': at.toUtc().toIso8601String(),
    'source': source,
    if (segment.isNotEmpty) 'segment': segment,
    'status': status,
    if (failed) 'failed': true,
    if (warn) 'warn': true,
    if (metrics.isNotEmpty) 'metrics': metrics,
    if (facts.isNotEmpty) 'facts': facts,
    if (detail.isNotEmpty) 'detail': detail,
    if (bars.isNotEmpty)
      'bars': [
        for (final b in bars) [b.$1, b.$2, b.$3],
      ],
  };

  static List<Observation> read(Object? raw) {
    if (raw is! List || raw.length > 20000) return const [];
    final rows = <Observation>[];
    for (final item in raw) {
      if (item case {
        'at': String stamp,
        'source': String name,
        'status': String status,
      }) {
        final time = DateTime.tryParse(stamp);
        if (time == null ||
            !time.isUtc ||
            time.year < 1970 ||
            time.year > 9999) {
          continue;
        }
        final metrics = <String, double>{};
        if (item['metrics'] case Map m when m.length <= 100) {
          for (final e in m.entries) {
            if (e.key is String &&
                e.value is num &&
                (e.value as num).abs() <= 1e18) {
              metrics[e.key as String] = (e.value as num).toDouble();
            }
          }
        }
        final facts = <String, String>{};
        if (item['facts'] case Map f when f.length <= 100) {
          for (final e in f.entries) {
            if (e.key is String && e.value is String) {
              facts[e.key as String] = e.value as String;
            }
          }
        }
        final bars = <(String, double, double)>[];
        if (item['bars'] case List b when b.length <= 500) {
          for (final v in b) {
            if (v case [
              String label,
              num x,
              num width,
            ] when x >= 0 && width >= 0 && x + width < 1e12) {
              bars.add((label, x.toDouble(), width.toDouble()));
            }
          }
        }
        rows.add(
          Observation(
            time.toLocal(),
            name,
            status,
            failed: item['failed'] == true,
            warn: item['warn'] == true,
            segment: item['segment'] is String ? item['segment'] as String : '',
            metrics: metrics,
            facts: facts,
            bars: bars,
            detail: item['detail'] is String ? item['detail'] as String : '',
          ),
        );
      }
    }
    return rows;
  }
}

class Distribution {
  Distribution(Iterable<double> values) : sorted = values.toList()..sort();
  final List<double> sorted;
  double get average => sorted.reduce((a, b) => a + b) / sorted.length;
  double percentile(int p) => sorted[(p * sorted.length / 100).ceil() - 1];
  double get deviation => math.sqrt(_variance());
  double _variance() {
    final mean = average;
    return sorted.fold<double>(0, (s, v) => s + (v - mean) * (v - mean)) /
        sorted.length;
  }
}

typedef Incident = ({
  Observation first,
  Duration duration,
  int count,
  bool open,
});

class SeriesAnalysis {
  SeriesAnalysis(
    Iterable<Observation> input, {
    int minutes = 0,
    DateTime? end,
  }) {
    rows = input.toList()..sort((a, b) => a.at.compareTo(b.at));
    if (rows.isEmpty) return;
    if (minutes > 0) {
      final cutoff = (end ?? rows.last.at).subtract(Duration(minutes: minutes));
      rows.removeWhere((e) => e.at.isBefore(cutoff));
    }
    final values = <String, List<double>>{};
    final open = <(String, String), (Observation, int, DateTime)>{};
    for (final row in rows) {
      for (final e in row.metrics.entries) {
        (values[e.key] ??= []).add(e.value);
      }
      if (row.skipped) continue;
      // 双栈模式解析失败时只有一个域名样本，恢复时返回的是各协议族的服务样本。
      final target = row.facts['监测目标'];
      if (target != null && target != row.source && row.facts['DNS'] == '成功') {
        final dns = open.remove((row.segment, target));
        if (dns != null) {
          incidents.add((
            first: dns.$1,
            duration: row.at.difference(dns.$1.at),
            count: dns.$2,
            open: false,
          ));
        }
      }
      var prior = open[row.seriesKey];
      if (prior != null &&
          row.failed &&
          prior.$1.facts['异常阶段'] != row.facts['异常阶段']) {
        // 错误类别改变时终止上一段，未观测到恢复，不推算缺测区间。
        incidents.add((
          first: prior.$1,
          duration: prior.$3.difference(prior.$1.at),
          count: prior.$2,
          open: true,
        ));
        prior = null;
      }
      if (row.failed) {
        open[row.seriesKey] = (prior?.$1 ?? row, (prior?.$2 ?? 0) + 1, row.at);
      } else if (prior != null) {
        incidents.add((
          first: prior.$1,
          duration: row.at.difference(prior.$1.at),
          count: prior.$2,
          open: false,
        ));
        open.remove(row.seriesKey);
      }
    }
    for (final v in open.values) {
      incidents.add((
        first: v.$1,
        duration: v.$3.difference(v.$1.at),
        count: v.$2,
        open: true,
      ));
    }
    for (final e in values.entries) {
      numbers[e.key] = Distribution(e.value);
    }
  }
  late final List<Observation> rows;
  final numbers = <String, Distribution>{};
  final incidents = <Incident>[];
  String get interruptions {
    if (!rows.any((r) => r.facts.containsKey('阈值'))) return '';
    final outages = incidents.where(
      (e) =>
          e.first.facts['异常阶段'] == 'ICMP' &&
          e.count >= (int.tryParse(e.first.facts['阈值'] ?? '') ?? 1),
    );
    final longest = outages.fold(
      Duration.zero,
      (a, b) => a > b.duration ? a : b.duration,
    );
    return '达到阈值的 ICMP 中断 ${outages.length} 段 · 最长 ${spanLabel(longest)}（按对象分别统计）';
  }

  int get failures => rows.where((e) => !e.skipped && e.failed).length;
  late final evaluated = rows.where((e) => !e.skipped).length;
  String get availability => evaluated == 0
      ? '—'
      : '${(100 * (1 - failures / evaluated)).toStringAsFixed(1)}%';
}

String number(num value) =>
    value.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '');
String spanLabel(Duration d) => d.inMinutes > 0
    ? '${d.inMinutes} 分 ${d.inSeconds % 60} 秒'
    : '${number(d.inMilliseconds / 1000)} 秒';

/// 同一来源按实际采样时间比较，失败或缺测不视为地址清空。
Map<Observation, String> changes(
  List<Observation> rows, {
  bool compareRuns = false,
}) {
  final previous = <(String, String), Map<String, String>>{};
  final out = <Observation, String>{};
  for (final row in rows) {
    if (row.skipped) continue;
    final old = previous.putIfAbsent(
      compareRuns ? ('', row.source) : row.seriesKey,
      () => {},
    );
    final diff = <String>[];
    for (final field in [
      '状态',
      '地址集',
      '应答集',
      '各记录 TTL',
      '请求地址',
      '跳转地址',
      '判断条件',
      '证书指纹',
      '颁发机构',
      '到期时间',
      '目标 IP',
      '默认网关',
      'DNS',
      '网卡',
      '路径',
      '异常阶段',
      '业务判断',
    ]) {
      final value = field == '状态' ? row.status : row.facts[field];
      if (value == null || value == '—') continue;
      final before = old[field];
      old[field] = value;
      if (before == null || before == value) continue;
      if (field == '地址集' || field == '应答集') {
        final a = before.split('\n').where((s) => s.isNotEmpty).toSet();
        final b = value.split('\n').where((s) => s.isNotEmpty).toSet();
        if (b.difference(a).isNotEmpty) {
          diff.add('新增 ${b.difference(a).join(", ")}');
        }
        if (a.difference(b).isNotEmpty) {
          diff.add('消失 ${a.difference(b).join(", ")}');
        }
      } else {
        diff.add('$field  $before → $value');
      }
    }
    if (row.facts['事件'] case final event?) diff.add(event);
    if (diff.isNotEmpty) out[row] = diff.join('\n');
  }
  return out;
}

String rates(List<Observation> rows) {
  final lines = <String>[];
  for (final key in [
    'DNS',
    '命令',
    'Ping',
    'TCP',
    'TLS',
    'HTTP 响应',
    'HTTP 2xx',
    '业务判断',
  ]) {
    var success = 0, fail = 0, unknown = 0;
    final lookups = <(String, String, DateTime)>{};
    for (final r in rows) {
      if (r.skipped) continue;
      // 同一次查询的 IPv4 和 IPv6 各自测服务，DNS 只执行了一次。
      final target = r.facts['监测目标'];
      if (key == 'DNS' &&
          target != null &&
          !lookups.add((r.segment, target, r.at))) {
        continue;
      }
      switch (r.facts[key]) {
        case '成功':
          success++;
        case '失败':
          fail++;
        case '无法判断':
          unknown++;
      }
    }
    final total = success + fail;
    if (total > 0) {
      final bad = key == 'DNS' || key == 'Ping' || key == '命令';
      final n = bad ? fail : success;
      final label = key == 'Ping'
          ? 'ICMP 丢包率'
          : key == 'HTTP 响应'
          ? 'HTTP 响应率'
          : '$key ${bad ? "失败率" : "成功率"}';
      lines.add('$label  ${number(n * 100 / total)}%（$n/$total）');
    }
    if (unknown > 0) lines.add('$key无法判断 $unknown 次');
  }
  return lines.join('   ·   ');
}

String diagnosis(SeriesAnalysis analysis) {
  final rows = analysis.rows;
  if (rows.isEmpty) return '该时段无采样';
  final issues = <String, int>{};
  final ips = <String, int>{};
  final phases = <String, double>{};
  final clocks = <String, double>{};
  final answers = <(String, String), String>{};
  var repeats = 0, stable = 0;
  for (final r in rows) {
    final facts = r.facts;
    if (r.abnormal) {
      final stage = facts['异常阶段'] ?? (r.failed ? '检测失败' : r.status);
      issues[stage] = (issues[stage] ?? 0) + 1;
    }
    if (facts['地址集'] case final addresses?) {
      for (final ip in addresses.split('\n').where((s) => s.isNotEmpty)) {
        ips[ip] = (ips[ip] ?? 0) + 1;
      }
    }
    final set = facts['地址集'] ?? facts['应答集'];
    if (set != null) {
      if (answers.containsKey(r.seriesKey)) {
        repeats++;
        if (answers[r.seriesKey] == set) stable++;
      }
      answers[r.seriesKey] = set;
    }
    if (r.metrics['偏差 ms'] case final v?) {
      if ((r.metrics['往返 ms'] ?? 0) <= 1000) clocks[r.source] = v;
    }
    for (final (label, _, elapsed) in r.bars) {
      phases[label] = (phases[label] ?? 0) + elapsed;
    }
  }
  final sorted = issues.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  final slow = phases.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  final recent = rows.where((r) => r.abnormal).lastOrNull;
  final cause = sorted.firstOrNull?.key ?? '';
  final hint = switch (cause) {
    'DNS' || 'DNS 解析' => '核对解析器和域名记录。解析失败时没有向目标发包。',
    '本机命令' => '检查本机 Ping 命令、权限及原始错误。',
    'ICMP' => '对照同轮网关、参考设备和应用层响应。仅凭 ICMP 无回复无法定位故障节点。',
    'TCP 连接' => '核对目标地址、服务端口和连接错误。',
    '证书校验' || 'TLS 握手' => '核对证书信任、域名、有效期及本机时间。',
    'HTTP 4xx' => '服务器已响应，请核对路径、请求参数和权限。',
    'HTTP 5xx' => '服务器已响应，请对照服务端及上游日志。',
    '业务判断' => '核对 JSON 字段路径、值类型及业务返回码。',
    '等待响应首字节' => '对照服务端处理耗时、并发量和网络往返延迟。',
    '偏差较大' => '对照低延迟时间源，检查系统自动校时。',
    _ => '打开异常采样查看原始结果，并与相邻正常采样对照。',
  };
  return [
    if (analysis.evaluated < rows.length)
      '已停止或未执行 ${rows.length - analysis.evaluated} 次，不计入成功率。',
    if (issues.isEmpty && analysis.evaluated > 0)
      '未发现被标为异常的采样。'
    else if (issues.isNotEmpty) ...[
      '异常分布  ${sorted.take(6).map((e) => "${e.key} ${e.value} 次").join(" · ")}',
      if (recent != null) '最近异常  ${recent.source} · ${recent.status}',
      if (recent?.facts['异常阶段'] case final stage?) '异常阶段  $stage',
      if (recent?.facts['判断依据'] case final basis?) '同轮判断  $basis',
      '建议  $hint',
    ],
    if (slow.isNotEmpty && slow.first.value > 0)
      '耗时最多  ${slow.first.key} · 占已测阶段 ${number(100 * slow.first.value / slow.fold<double>(0, (a, b) => a + b.value))}%（不重复累加 TTFB 和总耗时）',
    if (repeats > 0) '同源应答集未变化  $stable/$repeats 次相邻有效查询',
    if (ips.isNotEmpty)
      '地址出现次数（按来源计）  ${ips.entries.map((e) => "${e.key} ×${e.value}").join("  ")}',
    if (clocks.length > 1)
      '各源最近偏差极差  ${number(clocks.values.reduce(math.max) - clocks.values.reduce(math.min))} ms · ${clocks.length} 个时间源',
  ].join('\n');
}

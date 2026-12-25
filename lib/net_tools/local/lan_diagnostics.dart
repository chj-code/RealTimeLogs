import 'dart:async';
import 'dart:io';

import '../../shared/diagnostics/ui/net_ui.dart';
import '../core/latency_stats.dart';
import '../core/net_system.dart';
import '../logs/monitor_log.dart';
import '../logs/probe_log.dart';

class LanPeer {
  const LanPeer(this.label, this.ip);
  final String label, ip;

  static List<LanPeer> parse(String text) {
    final result = <LanPeer>[];
    final seen = <InternetAddress>{};
    for (final (i, line) in text.split('\n').indexed) {
      if (line.trim().isEmpty) continue;
      final parts = line.trim().split(RegExp(r'\s+'));
      final ip = InternetAddress.tryParse(parts.removeLast());
      if (ip == null ||
          ip.isMulticast ||
          ip.isLoopback ||
          ip.rawAddress.every((b) => b == 0) ||
          ip.address == '255.255.255.255') {
        throw FormatException('第 ${i + 1} 行请填写单个设备 IP，别名放在 IP 前面');
      }
      if (!seen.add(ip)) throw FormatException('第 ${i + 1} 行 IP 重复');
      if (result.length >= 6) throw const FormatException('最多添加 6 台参考设备');
      final alias = parts.join(' ');
      if (alias.length > 32) {
        throw FormatException('第 ${i + 1} 行别名请控制在 32 个字符以内');
      }
      result.add(
        LanPeer(
          alias.isEmpty ? '参考设备 ${result.length + 1}' : alias,
          ip.address,
        ),
      );
    }
    return result;
  }
}

class LanNetwork {
  const LanNetwork(this.adapters, this.gateway);
  // null 表示系统读取失败，空列表才表示没有地址。
  final List<String>? adapters;
  final String? gateway;

  String get summary {
    final cards = adapters;
    final names = cards == null
        ? '读取失败'
        : cards.isEmpty
        ? '无可用地址'
        : cards.join('、');
    return '本机网卡 · $names    默认网关 · ${gateway ?? "未获取"}';
  }
}

typedef LanReading = ({
  String label,
  String host,
  PingResult result,
  double elapsedMs,
});
typedef LanRound = ({
  DateTime start,
  LanNetwork network,
  List<LanReading> readings,
});

/// 仅读取本机状态，并对用户指定的设备与默认网关发送单次 Ping。
class LanProbe {
  const LanProbe();

  Future<LanNetwork> readNetwork(NetProcesses commands) async {
    final routeTask = NetSystem.defaultRoute(processes: commands);
    List<NetworkInterface>? cards;
    try {
      cards = await NetworkInterface.list().timeout(const Duration(seconds: 2));
    } on SocketException {
      cards = null;
    } on TimeoutException {
      cards = null;
    }
    final route = await routeTask;
    final adapters = <String>[];
    for (final card in cards ?? const <NetworkInterface>[]) {
      final ips = card.addresses.map((a) => a.address).toList();
      if (ips.isEmpty) continue;
      final primary =
          route?.adapter == card.name || ips.contains(route?.adapter);
      final label = '${card.name} · ${ips.join(" / ")}';
      if (primary) {
        adapters.insert(0, '$label（默认出口）');
      } else {
        adapters.add(label);
      }
    }
    return LanNetwork(cards == null ? null : adapters, route?.gateway);
  }

  Future<PingResult> ping(
    String address,
    Duration timeout,
    NetProcesses commands,
  ) => NetSystem.pingOnce(address, timeout: timeout, processes: commands);

  Future<LanRound> sample(
    String target,
    List<LanPeer> peers,
    Duration timeout,
    NetProcesses commands,
  ) async {
    final network = await readNetwork(commands);
    final start = DateTime.now();
    final addresses = <String>{};
    final candidates = [
      LanPeer('目标', target),
      if (network.gateway case final ip?) LanPeer('默认网关', ip),
      ...peers,
    ];
    Future<LanReading> measure(LanPeer peer) async {
      final watch = Stopwatch()..start();
      final result = await ping(peer.ip, timeout, commands);
      return (
        label: peer.label,
        host: peer.ip,
        result: result,
        elapsedMs: watch.elapsedMicroseconds / 1000,
      );
    }

    final results = await Future.wait([
      if (!commands.stopped)
        for (final peer in candidates)
          if (addresses.add(
            InternetAddress.tryParse(peer.ip)?.address ?? peer.ip,
          ))
            measure(peer),
    ]);
    // 域名与网关或参考设备解析到同一 IP 时，不能把它们作为两份独立证据。
    addresses.clear();
    final readings = results
        .where((r) => addresses.add(r.result.targetIp ?? r.host))
        .toList();
    return (start: start, network: network, readings: readings);
  }
}

class LanNode {
  LanNode(this.label, this.host);
  final String label, host;
  final latency = LatencyStats();
  late PingResult latest;
  int misses = 0;
  int slow = 0;
  DateTime? firstMiss;
  String get address => latest.targetIp ?? host;
  bool get unavailable => latest.resolutionFailed || latest.commandFailed;
  String get status => latest.ok
      ? (slow >= 3 ? '持续偏慢' : '已响应')
      : latest.targetIp == null
      ? '解析失败'
      : unavailable
      ? '采样失败'
      : '未响应 ×$misses';

  void add(DateTime at, PingResult result) {
    latest = result;
    latency.record(result);
    slow = result.ms != null && result.ms! > TimingKind.rtt.good ? slow + 1 : 0;
    if (result.ok || unavailable) {
      firstMiss = null;
      misses = 0;
    } else {
      firstMiss ??= at;
      misses++;
    }
  }

  String get summary =>
      '$label · $address · $status · ${fmtMs(latency.last)} · 未响应 ${latency.lost}/${latency.sent}';
}

/// 按轮对照当前节点，保留原始采样和发生状态变化时的现场。
class LanSession {
  LanSession(this.threshold);
  final int threshold;
  final log = MonitorLog(multi: true);
  List<LanNode> nodes = [];
  final snapshots = <String>[];
  final events = <String>[];
  LanNetwork? network;
  int rounds = 0;
  String diagnosis = '正在读取本机网络…';
  String? alert;
  bool get abnormal => nodes.any((n) => n.misses >= threshold || n.slow >= 3);

  void gap(DateTime at) {
    for (final node in nodes) {
      node.misses = node.slow = 0;
      node.firstMiss = null;
      node.latency.breakContinuity();
    }
    log.gap();
    events.insert(0, '${probeStamp(at)}  采样间隔过长，连续计数已重置');
    if (events.length > 200) events.removeLast();
  }

  void add(LanRound round, int timeout, int interval) {
    if (round.readings.isEmpty) return;
    rounds++;
    final at = round.start;
    final changes = <String>[];
    final previous = network;
    if (previous != null && previous.gateway != round.network.gateway) {
      changes.add(
        '默认网关变化 · ${previous.gateway ?? "未获取"} → ${round.network.gateway ?? "未获取"}',
      );
    }
    final before = previous?.adapters;
    final after = round.network.adapters;
    if (before != null &&
        after != null &&
        (before.toList()..sort()).join(',') !=
            (after.toList()..sort()).join(',')) {
      changes.add('网卡变化 · ${before.join(", ")} → ${after.join(", ")}');
    }
    network = round.network;
    final current = <LanNode>[];
    bool incident = false;
    for (final r in round.readings) {
      final node =
          nodes
              .where((n) => n.host == r.host && n.label == r.label)
              .firstOrNull ??
          LanNode(r.label, r.host);
      final since = node.firstMiss;
      final wasDown = node.misses >= threshold;
      final wasSlow = node.slow >= 3;
      node.add(at, r.result);
      current.add(node);
      if (node.misses == threshold || node.slow == 3) {
        incident = true;
        changes.add('${node.label} ${node.address} · ${node.status}');
      } else if (wasDown && r.result.ok && since != null) {
        final seconds = at.difference(since).inMilliseconds / 1000;
        changes.add(
          '${node.label} ${node.address} 恢复响应 · 持续 ${seconds.toStringAsFixed(1)} 秒',
        );
      } else if (wasSlow && node.slow == 0 && r.result.ok) {
        changes.add('${node.label} ${node.address} 延迟恢复');
      }
    }
    nodes = current;
    diagnosis = _diagnose();
    alert = changes.isEmpty ? null : changes.join(' · ');
    final comparison = [
      round.network.summary,
      for (final n in nodes) '同轮对照  ${n.summary}',
    ].join('\n');
    log.prepend([
      for (final (index, r) in round.readings.indexed)
        log.reading(
          sequence: rounds,
          start: at,
          host: r.host,
          result: r.result,
          elapsedMs: r.elapsedMs,
          timeout: timeout,
          interval: interval,
          stats: nodes[index].latency,
          misses: nodes[index].misses,
          threshold: threshold,
          diagnosis: diagnosis,
          event: alert,
          comparison: comparison,
          label: r.label,
        ),
    ]);
    if (alert != null) {
      events.insert(0, '${probeStamp(at)}  $alert');
      if (events.length > 200) events.removeLast();
    }
    if (incident) {
      snapshots.insert(
        0,
        [
          '${probeStamp(at)} · 第 $rounds 轮',
          diagnosis,
          round.network.summary,
          for (final n in nodes) '${n.summary} · ${n.latest.line}',
        ].join('\n'),
      );
      if (snapshots.length > 30) snapshots.removeLast();
    }
  }

  String _diagnose() {
    final target = nodes.first;
    final peers = nodes.skip(1);
    final up = peers.where((n) => n.latest.ok).toList();
    final missing = peers
        .where((n) => n.misses >= threshold && !n.unavailable)
        .toList();
    final down = target.misses >= threshold;
    if ((down || target.unavailable) &&
        network?.adapters?.isEmpty == true &&
        up.isEmpty) {
      return '本机未检测到可用网卡地址，请检查 Wi-Fi、网线及地址分配。';
    }
    if (target.latest.targetIp == null) {
      return '目标域名解析未完成，未向目标发送 Ping。请检查域名和 DNS。';
    }
    if (target.unavailable) return '本机无法执行 Ping，暂时无法判断链路。请查看采样详情。';
    if (down) {
      if (missing.isNotEmpty && up.isEmpty) {
        if (missing.any((n) => n.latency.received > 0)) {
          return '目标和对照节点同时无响应，疑似本机接入链路或共享网络异常。请核对网卡、AP 和交换机。';
        }
        return '对照节点尚未响应，缺少正常基线。请确认地址和设备是否允许 Ping。';
      }
      if (missing.isNotEmpty) return '部分节点仍可达。请对照未响应设备所在的网段和接入位置。';
      if (up.isNotEmpty) {
        return '${up.map((n) => n.label).join("、")}仍可达，疑似目标设备、其接入路径或 Ping 限制。';
      }
      return '目标持续无响应，缺少有效对照。可添加一台通常能 Ping 通的内网设备。';
    }
    if (!target.latest.ok) return '目标暂未响应，尚未达到连续丢包阈值。';
    if (target.slow >= 3) {
      return up.any((n) => n.slow >= 3)
          ? '目标与对照节点延迟同时升高，请检查本地网络拥塞。'
          : '目标延迟持续偏高，请对照网关和其他设备的趋势。';
    }
    if (missing.isNotEmpty) {
      return '目标仍可达，${missing.map((n) => n.label).join("、")}未响应。请确认设备是否限制 Ping。';
    }
    if (peers.any((n) => n.unavailable)) return '目标仍可达，部分参考设备采样失败。';
    if (peers.any((n) => !n.latest.ok)) return '目标仍可达，部分对照节点暂未响应，尚未达到连续丢包阈值。';
    if (peers.any((n) => n.slow >= 3)) return '目标仍可达，部分对照节点延迟持续偏高。';
    if (up.isEmpty) return '目标已响应，暂无可用对照。可添加其他内网设备。';
    return '目标与 ${up.length} 个对照节点均有响应。';
  }

  String get report => [
    '内网故障诊断 · 连续丢包阈值 $threshold',
    ?network?.summary,
    diagnosis,
    for (final n in nodes) n.summary,
    ...events,
    if (snapshots.isNotEmpty)
      '故障快照（最近 ${snapshots.length} 次）\n${snapshots.join("\n\n")}',
    '最近 ${log.rows.length} 条逐节点采样',
    log.tsv(),
  ].join('\n');
}

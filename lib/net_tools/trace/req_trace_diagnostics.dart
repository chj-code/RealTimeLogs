part of 'req_trace.dart';

/// 描述路由工具实际收到的回包，不能把中途未响应等同于转发中断。
extension RouteEvidence on ServerRoute {
  bool matches(ChainHop h) =>
      (!tcp || h.port == port) &&
      (h.remoteAddress == address ||
          h.connects.any((c) => c.address == address));

  // 连接尝试也会产生路由记录，只有实际建立连接的地址才能作为请求终点。
  bool connectedTo(ChainHop h) => matches(h) && isTarget(h.remoteAddress);

  Iterable<ChainHop> endpoints(RequestTrace trace, {ChainHop? focus}) =>
      (focus == null ? trace.allHops : [focus]).where(connectedTo);

  String observationFor(ChainHop h) => !running && !reached && connectedTo(h)
      ? '${h.endpointStatus}。路由探测 · $observation'
      : observation;

  String endpointRecord(ChainHop h) =>
      [h.endpointRecord, if (!running && !reached) '终点跳数未知'].join(' · ');

  String get protocol => tcp
      ? 'TCP $port'
      : !Platform.isWindows && address.contains(':')
      ? 'UDP / IPv6'
      : 'ICMP';

  bool isTarget(String? ip) =>
      ip != null &&
      (ip == address ||
          (address.contains(':') &&
              InternetAddress.tryParse(ip) ==
                  InternetAddress.tryParse(address)));

  bool get reached =>
      hops.isNotEmpty &&
      hops.last.notice == null &&
      isTarget(hops.last.address);

  RouteNode? get lastReply => hops.where((n) => !n.silent).lastOrNull;

  String nodeLabel(RouteNode node) {
    if (node.notice != null) return node.notice!;
    if (node.address == null && !node.silent) return '收到计时回复，地址未知';
    if (node.address == null) {
      final reply = lastReply;
      if (reply != null && reply.hop > node.hop) {
        final next = hops.firstWhere((n) => n.hop > node.hop && !n.silent);
        return '本跳未响应，后续有回包（第 ${next.hop} 跳）';
      }
      if (running || stopped) return '未响应';
      return reply != null &&
              node.hop == reply.hop + 1 &&
              node.hop < hops.last.hop
          ? '连续无响应起点'
          : '未响应';
    }
    if (isTarget(node.address)) return '目标回包';
    return !running && !stopped && identical(node, lastReply) ? '最后响应' : '';
  }

  String get observation {
    if (stopped) return '已停止追踪，仅保留已收到的结果';
    if (running) return '节点追踪中 · 已记录 ${hops.length} 跳';
    if (hops.isEmpty) return error == null ? '未采集到路由信息' : '节点追踪失败 · $error';
    final last = hops.last;
    final reply = lastReply;
    if (last.notice != null) {
      return '第 ${last.hop} 跳 ${last.address ?? '地址未知'} 报告${last.notice}。这是探测回报，不能确定谁限制了域名访问。';
    }
    if (reply == null) return '已记录 ${hops.length} 跳，均未响应，未测得完整路径';
    if (reached) {
      final gap = hops.any((n) => n.silent);
      return '第 ${last.hop} 跳收到目标回包 · ${_ms(last.minMs)}'
          '${gap ? '。中间有跳未响应，后续仍可达' : ''}';
    }
    final tail = last.hop <= reply.hop
        ? '未见目标回包'
        : last.hop == reply.hop + 1
        ? '第 ${last.hop} 跳未响应，未见目标回包'
        : '第 ${reply.hop + 1}–${last.hop} 跳未响应，未见目标回包';
    return '最后响应为第 ${reply.hop} 跳 ${reply.address ?? '地址未知'}（${_ms(reply.minMs)}）。$tail';
  }
}

/// 请求层的证据独立于逐跳探测，不推算额外跳数，也不用建连耗时代替探测往返时间。
extension RequestEndpoint on ChainHop {
  String get endpointStatus => [
    'TCP 已连接',
    if (status != null) '已收到 HTTP $status',
    if (wasStopped)
      '请求已停止'
    else if (error != null)
      '$stage失败 · $error'
    else if (status == null)
      stage,
  ].join(' · ');

  String get endpointRecord {
    final attempt = connects
        .where((c) => c.address == remoteAddress && c.error == null)
        .lastOrNull;
    return [
      '请求终点',
      '$label ${uri.host} → $remote',
      endpointStatus,
      if (attempt != null) 'TCP 建连 ${_ms(attempt.ms)}',
      if (cdn != null && !cdn!.isEmpty) '${cdn!.summary}（回源路径不可见）',
    ].join(' · ');
  }
}

String _connectionReason(String error) {
  final text = error.toLowerCase();
  if (text.contains('timeout') ||
      text.contains('timed out') ||
      text.contains('超时')) {
    return '连接超时';
  }
  if (text.contains('refused') || text.contains('拒绝')) return '连接被拒绝';
  if (text.contains('reset') || text.contains('重置')) return '连接被重置';
  if (text.contains('unreachable') ||
      text.contains('no route') ||
      text.contains('不可达')) {
    return '网络或主机不可达';
  }
  return '连接失败';
}

/// 只使用当前请求和已选节点追踪产生的证据。概览和导出报告使用同一口径。
List<TraceDetail> accessDiagnosis(ChainHop h, RequestTrace trace) {
  final out = <TraceDetail>[];
  if (h.wasStopped || h.totalMs == null) return out;
  final httpError = (h.status ?? 0) >= 400;
  final failed = h.connects.where((c) => c.error != null).toList();
  if (h.error == null && !httpError && failed.isEmpty) return out;
  void row(String label, String value, [String? tone]) {
    out.add((group: '访问诊断', label: label, value: value, tone: tone));
  }

  final stage = h.stage;
  if (h.error != null) {
    final reason = switch (stage) {
      'DNS 解析' => '系统解析失败，主请求未进入 TCP 连接。没有目标 IP 时无法追踪节点。',
      'TCP 连接' => 'TCP 未建立。尚未发送 HTTP 请求，无法归因到具体网址路径。',
      'TLS 握手' when h.tls?.certificateError != null =>
        'TCP 已连接，证书未通过系统校验，未发送 HTTP 请求。',
      'TLS 握手' => 'TCP 已连接，TLS 握手未完成，未发送 HTTP 请求。',
      '发送请求' => '连接已建立，请求写入未完成，无法确认服务端收到的内容。',
      '等待响应' => '请求已写出，尚未收到响应首字节。',
      '接收响应' => '已收到 ${h.wireBytes} 字节，响应未能完整读取或解析。',
      _ => '本次请求未完成。',
    };
    row('失败阶段', '$stage · ${h.error}', 'error');
    row('已知进度', reason);
    if (stage == 'DNS 解析') {
      final dns = h.dns;
      final answers = dns.records
          .where((r) => r.type == DnsType.a.code || r.type == DnsType.aaaa.code)
          .map((r) => r.data);
      row(
        '直接查询 DNS',
        [
          ?dns.server,
          ...dns.results,
          ?dns.queryError,
          if (answers.isNotEmpty) '直接查询返回 ${answers.join('、')}，与系统解析结果不同',
          if (dns.results.isEmpty && dns.queryError == null) '暂无结果',
        ].join(' · '),
      );
    }
    if (stage == 'TLS 握手' && h.tls?.sni != null) row('SNI', h.tls!.sni!);
  } else if (httpError) {
    final reason = switch (h.status) {
      401 => '需要身份验证',
      403 => '请求被拒绝，请检查访问权限及响应正文',
      429 => '请求频率受限',
      451 => '响应方声明因法律原因限制访问',
      _ => '已收到 HTTP 错误响应，请查看响应头和正文',
    };
    row('HTTP 响应', 'HTTP ${h.status} · $reason。仅凭状态码无法定位拦截节点。', 'error');
  } else {
    row('地址回退', '部分地址连接失败，随后通过 ${h.remote} 收到 HTTP ${h.status}。', 'warn');
  }
  row('请求目标', '${h.label} · ${h.request.method} ${h.uri}');
  for (final c in failed) {
    final endpoint = c.address.contains(':')
        ? '[${c.address}]:${h.port}'
        : '${c.address}:${h.port}';
    row(
      _connectionReason(c.error!),
      '$endpoint · ${_ms(c.ms)} · ${c.error}',
      'warn',
    );
  }
  final routes = trace.routesFor(h).toList();
  for (final r in routes) {
    row(
      '节点路径',
      '${r.address} · ${r.protocol} · ${r.observationFor(h)}',
      r.reached ? null : 'warn',
    );
  }
  if (routes.any((r) => !r.running && !r.stopped && !r.reached)) {
    row('判断限制', '路由探测与实际请求分开进行。部分设备不回复探测，最后响应节点和无响应区间都不能证明发生了封锁。');
  } else if (stage == 'TCP 连接' && routes.any((r) => r.reached)) {
    row('判断限制', '目标回复了路由探测，但本次 TCP 未建立。无法据此确定具体拦截位置。');
  }
  return out;
}

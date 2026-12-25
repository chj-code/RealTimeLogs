part of 'net_ui.dart';

typedef LogLineState = NetState? Function(int index, String line);

/// 结构化检测直接使用原始状态。文本规则只用于工具生成的事件和旧历史。
abstract final class NetLog {
  static final _timeout = RegExp(
    r'超时(?!\s*\d)|无响应|timed?\s*out|timeout(?:exception)?\b|ETIMEDOUT|未收到响应|未在 \d+ 秒内|Future not completed',
    caseSensitive: false,
  );
  static final _http = RegExp(
    r'^(?:HTTP(?:/\d+(?:\.\d+)?)?|状态)\s+(\d{3})\b',
    caseSensitive: false,
  );
  static final _sample = RegExp(r'^#\d+\s+(?:\d\d:\d\d:\d\d\.\d{3}\s+)?');
  static final _stamp = RegExp(r'^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\s+');
  static final _error = RegExp(
    r'失败(?!\s*0(?:\D|$))|出错|错误|拒绝|不可达|无法|未通过|已过期|尚未生效|连接断开：|客户端断开：|异常|error\b|refused|unreachable|exception\b',
    caseSensitive: false,
  );
  static final _connected = RegExp(
    r'^(已连接|已订阅|已取消订阅|客户端接入|开始监听|UDP 已绑定|恢复响应|再次响应|校验通过|成功|结果：偏差|采用往返最短|系统解析|来源：|完成 · 下载|iperf3 测试完成)',
  );
  static final _dnsError = RegExp(
    r'^(?:状态 )?(FORMERR|SERVFAIL|NXDOMAIN|NOTIMP|REFUSED|RCODE )',
  );
  static final _loss = RegExp(r'· 丢包 (\d+)（');
  static final _batchCount = RegExp(r'正常 (\d+) · 提醒 (\d+) · 失败 (\d+)');
  static final _numberedPing = RegExp(r'^[\d.]+ ms\s+TTL=');

  static NetState? http(String text) {
    final code = int.tryParse(_http.firstMatch(text)?.group(1) ?? '');
    if (code == null) return null;
    if (code == 408 || code == 504) return NetState.timeout;
    if (code >= 400) return NetState.error;
    if (code >= 300) return NetState.warn;
    return code >= 200 ? NetState.ok : NetState.idle;
  }

  static NetState failure(String text) =>
      _timeout.hasMatch(text) ? NetState.timeout : NetState.error;

  static NetState status(NetStatus result) {
    final code = http(result.text);
    if (code == NetState.error ||
        code == NetState.timeout ||
        code == NetState.warn) {
      return code!;
    }
    if (result.state == NetState.error) return failure(result.text);
    return result.state;
  }

  static NetState? event(String text) {
    if (text.startsWith('部分查询失败') || text.startsWith('没有查到 IP 地址')) {
      return NetState.warn;
    }
    if (_connected.hasMatch(text)) return NetState.ok;
    if (text.startsWith('开始监测') || text.contains('自动重连')) {
      return NetState.running;
    }
    if (_timeout.hasMatch(text)) return NetState.timeout;
    if (_error.hasMatch(text) ||
        text.startsWith('首次丢包') ||
        text.startsWith('丢包')) {
      return NetState.error;
    }
    if (text.contains('停止') ||
        text.contains('断开') ||
        text.contains('关闭') ||
        text.contains('临近到期')) {
      return NetState.warn;
    }
    return null;
  }

  static NetState? historyState(String tool, String text) {
    final lines = const LineSplitter().convert(
      text.substring(0, text.length.clamp(0, 4096)),
    );
    if (lines.isEmpty) return null;
    final first = line(0, lines.first);
    if (first != null) return first;
    if (lines.length > 1 &&
        (tool == 'HTTP / TLS' || tool == 'DNS 查询' || tool == '域名查 IP')) {
      final summary = lines[1];
      return line(1, summary) ?? event(summary) ?? NetState.error;
    }
    if (tool == 'Whois' || tool == '网速测试') return event(lines.first);
    return null;
  }

  static Color noteColor(BuildContext context, String text) =>
      netStateColor(context, event(text) ?? NetState.idle);

  /// 已生成的报告、逐次采样文本和链路详情。不对任意消息载荷或 HTTP 正文套用规则。
  static NetState? line(int index, String raw) {
    if (raw.isEmpty || raw.startsWith(' ')) return null;
    if (raw.startsWith('【')) return NetState.running;
    final prefix = _sample.firstMatch(raw);
    final line = prefix == null
        ? raw.replaceFirst(_stamp, '')
        : raw.substring(prefix.end);
    if (line.contains('  收齐响应头  ')) {
      final start = line.indexOf('HTTP/');
      if (start >= 0) return http(line.substring(start));
    }
    final code = http(line);
    if (code != null) return code;
    final counts = _batchCount.firstMatch(line);
    if (counts != null) {
      if (counts[3] != '0') {
        return counts[1] == '0' ? NetState.error : NetState.warn;
      }
      return counts[2] == '0' ? NetState.ok : NetState.warn;
    }
    if (line.startsWith('状态 NOERROR') ||
        line.startsWith('NOERROR') ||
        line.startsWith('系统解析')) {
      return line.contains(' · 0 条应答') ? NetState.warn : NetState.ok;
    }
    if (_dnsError.hasMatch(line)) return NetState.error;
    if (prefix != null) {
      if (_numberedPing.hasMatch(line) || line.startsWith('偏差 ')) {
        return NetState.ok;
      }
      return event(line) ?? NetState.error;
    }
    if (_stamp.hasMatch(raw)) return event(line);
    final lost = _loss.firstMatch(line);
    if (lost != null) {
      if (line.contains('手动停止')) return NetState.warn;
      if (lost[1] == '0') return NetState.ok;
      if (line.contains('发送 ${lost[1]} · 丢包')) return NetState.error;
      return NetState.warn;
    }
    if (line.startsWith('上传：') || line.startsWith('下载：')) {
      return line.startsWith('发送 ', 3) ? NetState.ok : failure(line);
    }
    if (line.startsWith('成功') || line.startsWith('恢复响应')) return NetState.ok;
    if (line.startsWith('超时') && _timeout.hasMatch(line)) {
      return NetState.timeout;
    }
    if (line.startsWith('正在测试')) return NetState.running;
    if (line.startsWith('完成 · 下载') || line.startsWith('iperf3 测试完成')) {
      return NetState.ok;
    }
    if (line.startsWith('部分查询失败') ||
        line.startsWith('没有查到 IP 地址') ||
        line.startsWith('手动停止') ||
        line.startsWith('没有应答记录') ||
        line.startsWith('已停止') ||
        line.startsWith('已达到')) {
      return NetState.warn;
    }
    if (line.startsWith('结果  ')) {
      return http(line.substring(4).trimLeft()) ?? event(line);
    }
    if (line.startsWith('证书校验  ')) {
      return line.endsWith('未通过')
          ? NetState.error
          : line.endsWith('通过')
          ? NetState.ok
          : null;
    }
    if (line.contains('  TLS 就绪  ')) {
      return line.contains('未通过') ? NetState.error : NetState.ok;
    }
    if (line.startsWith('http') && line.contains('    ')) {
      return event(line.substring(line.indexOf('    ') + 4));
    }
    if (line.startsWith('结果：') || line.startsWith('采用往返最短')) return NetState.ok;
    if (line.startsWith('来源：')) return NetState.ok;
    if (line.startsWith('失败') ||
        line.startsWith('全部失败') ||
        line.startsWith('域名解析失败') ||
        line.startsWith('查询失败') ||
        line.startsWith('测试失败') ||
        line.startsWith('检测超时') ||
        line.startsWith('请求超时') ||
        line.startsWith('SocketException')) {
      return failure(line);
    }
    return null;
  }
}

/// 合并相邻同色行，保持原换行和选择范围，复制和导出仍使用原始文本。
TextSpan netLogSpan(BuildContext context, String text, LogLineState classify) {
  final spans = <TextSpan>[];
  NetState? previous;
  var start = 0, offset = 0, index = 0;
  void append(int end) {
    if (end <= start) return;
    spans.add(
      TextSpan(
        text: text.substring(start, end),
        style: previous == null
            ? null
            : TextStyle(
                color: netStateColor(context, previous),
                fontWeight: FontWeight.w500,
              ),
      ),
    );
    start = end;
  }

  while (offset < text.length) {
    final nl = text.indexOf('\n', offset);
    final end = nl < 0 ? text.length : nl;
    final line = text.substring(offset, end);
    final state = classify(
      index++,
      line.endsWith('\r') ? line.substring(0, line.length - 1) : line,
    );
    if (state != previous) {
      append(offset);
      previous = state;
    }
    offset = end + 1;
  }
  append(text.length);
  return TextSpan(children: spans);
}

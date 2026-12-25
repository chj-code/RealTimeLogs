import 'package:flutter/material.dart';

import '../shared/diagnostics/report_book.dart';
import '../shared/diagnostics/ui/net_ui.dart';
import '../shared/diagnostics/ui/tool_labels.dart';
import 'connectivity/tools_diagnose.dart';
import 'connectivity/tools_watch.dart';
import 'diagnostics/speed_tool.dart';
import 'diagnostics/tools_health.dart';
import 'diagnostics/tools_lab.dart';
import 'history/diagnostic_report.dart';
import 'history/tools_history.dart';
import 'http/http_editor.dart';
import 'http/http_request.dart';
import 'http/http_tool.dart';
import 'http/tools_compare.dart';
import 'local/tools_local.dart';
import 'query/domain_lookup.dart';
import 'query/tools_bandwidth.dart';
import 'query/tools_domain.dart';
import 'query/tools_query.dart';
import 'query/tools_subnet.dart';
import 'query/tools_time.dart';
import 'trace/tools_reqtrace.dart';

export 'http/http_tool.dart' show showLogHttpTrace;

/// 保留每种检测的原标识，历史记录、日志跳转和报告仍按具体模式区分。
enum _Family {
  connectivity('连通性检测', 'Ping · 监测 · 路由', ['Ping', '稳定性监测', '链路监测']),
  http('HTTP 诊断', '耗时 · 请求链路', ['HTTP / TLS', '请求链路追踪']),
  domain('域名解析', 'IP 汇总 · DNS 记录', ['域名查 IP', 'DNS 查询']);

  const _Family(this.name, this.hint, this.ids);
  final String name, hint;
  final List<String> ids;
}

class _ToolEntry {
  const _ToolEntry(
    this.group,
    this.id,
    this.icon,
    this.builder, {
    this.pollsWhenVisible = false,
  });
  final bool pollsWhenVisible;

  final String group;
  final String id;
  _Family? get family =>
      _Family.values.where((f) => f.ids.contains(id)).firstOrNull;
  String get label => family?.name ?? netToolLabel(id);
  final IconData icon;
  final Widget Function(bool active) builder;
}

/// 网络诊断、查询与计算、本机与局域网。
class NetToolsPage extends StatefulWidget {
  const NetToolsPage({
    super.key,
    required this.active,
    this.parseCurl,
    this.reports,
  });
  final CurlParser? parseCurl;
  final NetworkReports? reports;

  /// 页面是否可见。连接列表等轮询型工具在不可见时暂停刷新。
  final bool active;

  @override
  State<NetToolsPage> createState() => NetToolsPageState();
}

class NetToolsPageState extends State<NetToolsPage> {
  final _httpKey = GlobalKey<HttpToolState>();
  final _forms = <int, FocusNode>{};
  final _bodies = <(int, bool), Widget>{};
  final _menuItems = <int, ({bool selected, String running, Widget item})>{};
  int _inputRequest = 0;
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: () {
        if (widget.active) _activateInput(resuming: true);
      },
    );
    if (widget.active) _activateInput();
  }

  @override
  void didUpdateWidget(NetToolsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.parseCurl != oldWidget.parseCurl) {
      _bodies.removeWhere((key, _) => _tools[key.$1].family == _Family.http);
    }
    if (widget.active && !oldWidget.active) _activateInput();
  }

  // IndexedStack 保留了后台工具。只在切换时定位可用输入框，
  // 恢复窗口时仅重连已有焦点，不抢走另一分屏或弹窗的输入。
  void _activateInput({bool resuming = false}) {
    final request = ++_inputRequest;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          request != _inputRequest ||
          !widget.active ||
          ModalRoute.isCurrentOf(context) == false) {
        return;
      }
      final form = _forms[_index];
      if (form == null) return;
      for (final node in form.traversalDescendants) {
        if ((resuming || form.hasFocus) && !node.hasPrimaryFocus) continue;
        final editor = node.context
            ?.findAncestorStateOfType<EditableTextState>();
        if (editor == null ||
            editor.widget.focusNode != node ||
            editor.widget.readOnly) {
          continue;
        }
        editor.requestKeyboard();
        break;
      }
    });
  }

  final _lastMode = <_Family, String>{};
  final _targets = <String, TextEditingController>{
    for (final group in [_Family.connectivity, _Family.domain])
      for (final id in group.ids) id: TextEditingController(),
  };
  final _requests = {for (final id in _Family.http.ids) id: HttpProbeInput()};

  void _select(String id, {bool carryInput = true}) {
    final index = _tools.indexWhere((tool) => tool.id == id);
    if (index == _index) return;
    final family = _tools[index].family;
    final previous = _tools[_index];
    if (carryInput &&
        family != null &&
        family == previous.family &&
        !_running.contains(id)) {
      if (family == _Family.http) {
        final input = _requests[id]!;
        final method = input.method, imported = input.imported;
        input.fillFrom(_requests[previous.id]!);
        if (input.method != method || input.imported != imported) {
          _bodies.remove((index, false));
        }
      } else {
        final destination = _targets[id]!;
        var target = _targets[previous.id]!.text.trim();
        if (destination.text.isEmpty && target.isNotEmpty) {
          if (family == _Family.domain) {
            // 不把 URL 的路径、令牌或反查用的 IP 送进另一种查询。
            try {
              target = domainHost(target);
            } on FormatException {
              target = '';
            }
          }
          destination.text = target;
        }
      }
    }
    setState(() {
      if (family != null) _lastMode[family] = id;
      _index = index;
      if (!_visited.contains(index)) _visited.add(index);
    });
    _activateInput();
  }

  void openHttp(Map draft) {
    _select('HTTP / TLS', carryInput: false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _tools[_index].id == 'HTTP / TLS') {
        _httpKey.currentState?.edit(fromLog: draft);
      }
    });
  }

  late final _reports = widget.reports ?? NetworkReports();
  var _running = <String>{};

  void _watch(String tool, bool active) {
    if (!mounted || _running.contains(tool) == active) return;
    setState(() {
      _running = active ? {..._running, tool} : ({..._running}..remove(tool));
    });
  }

  Widget _panel(int i) {
    final tool = _tools[i];
    final active = widget.active && i == _index;
    // 工具仍保持挂载，让任务、输入和滚动位置延续。仅主动轮询的页面需要接收可见性变化。
    final child = _bodies.putIfAbsent((
      i,
      tool.pollsWhenVisible && active,
    ), () => tool.builder(active));
    final body = Focus(
      focusNode: _forms.putIfAbsent(
        i,
        () => FocusNode(skipTraversal: true, canRequestFocus: false),
      ),
      canRequestFocus: false,
      skipTraversal: true,
      descendantsAreFocusable: active,
      child: TickerMode(enabled: active, child: child),
    );
    final family = tool.family;
    if (family == null) return body;
    return NetToolModes(
      ids: family.ids,
      running: _running,
      select: _select,
      onBusy: (busy) => _watch(tool.id, busy),
      child: body,
    );
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    for (final form in _forms.values) {
      form.dispose();
    }
    for (final input in _targets.values) {
      input.dispose();
    }
    for (final input in _requests.values) {
      input.dispose();
    }
    if (widget.reports == null) _reports.dispose();
    super.dispose();
  }

  late final _tools = <_ToolEntry>[
    _ToolEntry(
      '网络诊断',
      'Ping',
      Icons.network_ping,
      (_) => PingTool(target: _targets['Ping']),
    ),
    _ToolEntry(
      '网络诊断',
      '稳定性监测',
      Icons.monitor_heart_outlined,
      (_) => StabilityTool(target: _targets['稳定性监测']),
    ),
    _ToolEntry(
      '网络诊断',
      'HTTP / TLS',
      Icons.http,
      (_) => HttpTool(
        key: _httpKey,
        parseCurl: widget.parseCurl,
        input: _requests['HTTP / TLS'],
      ),
    ),
    _ToolEntry(
      '网络诊断',
      '请求链路追踪',
      Icons.account_tree_outlined,
      (_) => RequestTraceTool(
        parseCurl: widget.parseCurl,
        input: _requests['请求链路追踪'],
      ),
    ),
    _ToolEntry(
      '网络诊断',
      '网络体检',
      Icons.health_and_safety_outlined,
      (_) => HealthTool(onRunning: (v) => _watch('网络体检', v)),
    ),
    _ToolEntry(
      '网络诊断',
      '证书监测',
      Icons.verified_user_outlined,
      (_) => CertificateTool(onMonitoring: (active) => _watch('证书监测', active)),
    ),
    _ToolEntry(
      '网络诊断',
      '环境对比',
      Icons.compare_arrows,
      (_) => const CompareTool(),
    ),
    _ToolEntry(
      '网络诊断',
      '链路监测',
      Icons.timeline,
      (_) => TraceMonitorTool(target: _targets['链路监测']),
    ),
    _ToolEntry('网络诊断', '网速测试', Icons.speed, (_) => const SpeedTool()),
    _ToolEntry(
      '网络诊断',
      '诊断报告',
      Icons.summarize_outlined,
      (_) => DiagnosticReportTool(book: _reports.book),
    ),
    _ToolEntry(
      '网络诊断',
      '检测历史',
      Icons.history,
      (_) => HistoryTool(history: _reports.history),
    ),
    _ToolEntry(
      '查询与计算',
      '域名查 IP',
      Icons.manage_search,
      (_) => DomainTool(target: _targets['域名查 IP']),
    ),
    _ToolEntry(
      '查询与计算',
      'DNS 查询',
      Icons.dns_outlined,
      (_) => DnsTool(target: _targets['DNS 查询']),
    ),
    _ToolEntry('查询与计算', '带宽换算', Icons.swap_horiz, (_) => const BandwidthTool()),
    _ToolEntry('查询与计算', '端口扫描', Icons.radar, (_) => const PortScanTool()),
    _ToolEntry(
      '查询与计算',
      '子网计算器',
      Icons.calculate_outlined,
      (_) => const SubnetTool(),
    ),
    _ToolEntry(
      '查询与计算',
      'Whois',
      Icons.badge_outlined,
      (_) => const WhoisTool(),
    ),
    _ToolEntry(
      '查询与计算',
      '网络授时',
      Icons.schedule,
      (active) => TimeSyncTool(active: active),
      pollsWhenVisible: true,
    ),
    _ToolEntry(
      '本机与局域网',
      '本机网络',
      Icons.lan_outlined,
      (_) => const LocalInfoTool(),
    ),
    _ToolEntry(
      '本机与局域网',
      '网络连接',
      Icons.cable,
      (active) => ConnectionsTool(active: active),
      pollsWhenVisible: true,
    ),
    _ToolEntry(
      '本机与局域网',
      '局域网扫描',
      Icons.travel_explore,
      (_) => const LanScanTool(),
    ),
    _ToolEntry(
      '本机与局域网',
      '网络唤醒',
      Icons.power_settings_new,
      (_) => const WakeOnLanTool(),
    ),
    for (final entry in const {
      LabMode.http: Icons.compare_arrows,
      LabMode.mtu: Icons.straighten,
      LabMode.traffic: Icons.stacked_line_chart,
      LabMode.wifi: Icons.wifi,
    }.entries)
      _ToolEntry(
        '专项诊断',
        entry.key.title,
        entry.value,
        (_) => NetworkLabTool(
          entry.key,
          onRunning: (v) => _watch(entry.key.title, v),
        ),
      ),
  ];

  int _index = 0;
  double _sidebar = 176;

  /// 打开过的工具保留状态，后台任务（如链路监测）切换后继续运行。
  final _visited = <int>[0];

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _menuItems.clear();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    String? lastGroup;
    final items = <Widget>[];
    for (var i = 0; i < _tools.length; i++) {
      final tool = _tools[i];
      final family = tool.family;
      if (family != null && tool.id != family.ids.first) continue;
      if (tool.group != lastGroup) {
        lastGroup = tool.group;
        items.add(
          Padding(
            padding: EdgeInsets.fromLTRB(12, items.isEmpty ? 4 : 14, 12, 6),
            child: Text(
              tool.group,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        );
      }
      final selected = family == null
          ? i == _index
          : family == _tools[_index].family;
      final running = (family?.ids ?? [tool.id])
          .where(_running.contains)
          .map(netToolLabel)
          .join('、');
      final cached = _menuItems[i];
      if (cached != null &&
          cached.selected == selected &&
          cached.running == running) {
        items.add(cached.item);
        continue;
      }
      final item = Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        child: Material(
          animationDuration: Duration.zero,
          color: selected
              ? scheme.primary.withValues(alpha: 0.14)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          child: InkWell(
            splashFactory: NoSplash.splashFactory,
            highlightColor: Colors.transparent,
            borderRadius: BorderRadius.circular(8),
            onTap: () => _select(_lastMode[family] ?? tool.id),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              child: Row(
                children: [
                  Icon(
                    tool.icon,
                    size: 17,
                    color: selected ? scheme.primary : scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Tooltip(
                      message:
                          family?.ids.map(netToolLabel).join(' / ') ??
                          tool.label,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            tool.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: selected
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                              color: selected ? scheme.primary : null,
                            ),
                          ),
                          if (family != null)
                            Text(
                              family.hint,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  if (running.isNotEmpty)
                    Tooltip(
                      message: '正在运行 · $running',
                      child: Icon(Icons.circle, size: 9, color: scheme.primary),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
      _menuItems[i] = (selected: selected, running: running, item: item);
      items.add(item);
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          width: _sidebar,
          decoration: BoxDecoration(
            color: scheme.surface,
            border: Border(
              right: BorderSide(color: scheme.outline.withValues(alpha: 0.6)),
            ),
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: items,
            ),
          ),
        ),
        MouseRegion(
          cursor: SystemMouseCursors.resizeColumn,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onHorizontalDragUpdate: (d) => setState(
              () => _sidebar = (_sidebar + d.delta.dx).clamp(140.0, 320.0),
            ),
            onDoubleTap: () => setState(() => _sidebar = 176),
            child: const SizedBox(width: 6),
          ),
        ),
        Expanded(
          child: ReportScope(
            book: _reports.book,
            child: IndexedStack(
              sizing: StackFit.expand,
              index: _visited.indexOf(_index),
              children: [for (final i in _visited) _panel(i)],
            ),
          ),
        ),
      ],
    );
  }
}

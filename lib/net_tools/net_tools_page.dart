import 'package:flutter/material.dart';

import 'diagnostic_report.dart';
import 'http_request.dart';
import 'network_history.dart';
import 'tool_labels.dart';
import 'tools_domain.dart';
import 'tools_history.dart';
import 'tools_bandwidth.dart';
import 'tools_compare.dart';
import 'tools_watch.dart';
import 'tools_debug.dart';
import 'tools_diagnose.dart';
import 'tools_local.dart';
import 'tools_query.dart';
import 'tools_reqtrace.dart';
import 'tools_subnet.dart';
import 'tools_time.dart';

class _ToolEntry {
  const _ToolEntry(this.group, this.id, this.icon, this.builder);

  final String group;
  final String id;
  String get label => netToolLabel(id);
  final IconData icon;
  final Widget Function(bool active) builder;
}

/// 两个顶栏页签共享同一份报告和历史，MQTT 分析结果仍可在网络工具中查看。
class NetworkReports {
  final history = NetworkHistory();
  late final book = ReportBook(history: history);

  void dispose() {
    book.dispose();
    history.dispose();
  }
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
  final _form = FocusNode(skipTraversal: true, canRequestFocus: false);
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
    if (widget.active && !oldWidget.active) _activateInput();
  }

  // IndexedStack 保留了后台工具。只在切换时定位可用输入框，
  // 恢复窗口时仅重连已有焦点，不抢走另一分屏或弹窗的输入。
  void _activateInput({bool resuming = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !widget.active ||
          ModalRoute.isCurrentOf(context) == false) {
        return;
      }
      for (final node in _form.traversalDescendants) {
        if ((resuming || _form.hasFocus) && !node.hasPrimaryFocus) continue;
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

  void openHttp(Map draft) {
    final index = _tools.indexWhere((tool) => tool.id == 'HTTP / TLS');
    setState(() {
      _index = index;
      _visited.add(index);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _httpKey.currentState?.edit(fromLog: draft);
    });
  }

  late final _reports = widget.reports ?? NetworkReports();
  final _running = <String>{};

  void _watch(String tool, bool active) {
    setState(() {
      if (active) {
        _running.add(tool);
      } else {
        _running.remove(tool);
      }
    });
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _form.dispose();
    if (widget.reports == null) _reports.dispose();
    super.dispose();
  }

  late final _tools = <_ToolEntry>[
    _ToolEntry('网络诊断', 'Ping', Icons.network_ping, (_) => const PingTool()),
    _ToolEntry(
      '网络诊断',
      '稳定性监测',
      Icons.monitor_heart_outlined,
      (_) => StabilityTool(onMonitoring: (active) => _watch('稳定性监测', active)),
    ),
    _ToolEntry(
      '网络诊断',
      '环境对比',
      Icons.compare_arrows,
      (_) => const CompareTool(),
    ),
    _ToolEntry('网络诊断', '链路监测', Icons.timeline, (_) => const TraceMonitorTool()),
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
      (_) => const DomainTool(),
    ),
    _ToolEntry('查询与计算', 'DNS 查询', Icons.dns_outlined, (_) => const DnsTool()),
    _ToolEntry(
      '查询与计算',
      'HTTP / TLS',
      Icons.http,
      (_) => HttpTool(key: _httpKey, parseCurl: widget.parseCurl),
    ),
    _ToolEntry(
      '查询与计算',
      '请求链路追踪',
      Icons.account_tree_outlined,
      (_) => RequestTraceTool(parseCurl: widget.parseCurl),
    ),
    _ToolEntry(
      '查询与计算',
      '证书监测',
      Icons.verified_user_outlined,
      (_) => CertificateTool(onMonitoring: (active) => _watch('证书监测', active)),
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
  ];

  int _index = 0;
  double _sidebar = 176;

  /// 打开过的工具保留状态，后台任务（如链路监测）切换后继续运行。
  final _visited = <int>{0};

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    String? lastGroup;
    final items = <Widget>[];
    for (var i = 0; i < _tools.length; i++) {
      final tool = _tools[i];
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
      final selected = i == _index;
      items.add(
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
          child: Material(
            color: selected
                ? scheme.primary.withValues(alpha: 0.14)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
            child: InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () {
                setState(() {
                  _index = i;
                  _visited.add(i);
                });
                _activateInput();
              },
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                child: Row(
                  children: [
                    Icon(
                      tool.icon,
                      size: 17,
                      color: selected
                          ? scheme.primary
                          : scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Tooltip(
                        message: tool.label,
                        child: Text(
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
                      ),
                    ),
                    if (_running.contains(tool.id))
                      Tooltip(
                        message: '正在监测',
                        child: Icon(
                          Icons.circle,
                          size: 9,
                          color: scheme.primary,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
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
            child: Focus(
              focusNode: _form,
              canRequestFocus: false,
              skipTraversal: true,
              descendantsAreFocusable: widget.active,
              child: IndexedStack(
                index: _index,
                children: [
                  for (var i = 0; i < _tools.length; i++)
                    _visited.contains(i)
                        ? _tools[i].builder(widget.active && i == _index)
                        : const SizedBox.shrink(),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

import 'package:flutter/material.dart';

import '../shared/diagnostics/report_book.dart';
import 'mqtt/mqtt_archive.dart';
import 'mqtt/tools_mqtt.dart';
import 'socket/socket_tool.dart';
import 'websocket/tools_ws.dart';

enum _Protocol {
  socket('TCP/UDP', Icons.swap_horiz),
  webSocket('WebSocket', Icons.electrical_services_outlined),
  mqtt('MQTT', Icons.hub_outlined);

  const _Protocol(this.label, this.icon);
  final String label;
  final IconData icon;
}

class ProtocolToolsPage extends StatefulWidget {
  const ProtocolToolsPage({super.key, required this.book});
  final ReportBook book;

  static Future<void> flushLogs() => MqttArchive.shared.flush();

  @override
  State<ProtocolToolsPage> createState() => ProtocolToolsPageState();
}

class ProtocolToolsPageState extends State<ProtocolToolsPage> {
  String? _topic;
  void openTopic(String topic) => setState(() {
    _selected = _Protocol.mqtt;
    _visited.add(_selected);
    _topic = topic;
  });
  String? _takeTopic() {
    final topic = _topic;
    _topic = null;
    return topic;
  }

  var _selected = _Protocol.socket;
  final _visited = {_Protocol.socket};

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ReportScope(
      book: widget.book,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Material(
            color: scheme.surfaceContainerLow,
            child: SizedBox(
              width: 50,
              child: ListView(
                padding: const EdgeInsets.symmetric(
                  horizontal: 5,
                  vertical: 10,
                ),
                children: [
                  for (final protocol in _Protocol.values)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Semantics(
                        selected: _selected == protocol,
                        button: true,
                        child: Ink(
                          decoration: BoxDecoration(
                            color: protocol == _selected
                                ? scheme.primaryContainer
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(9),
                          ),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(9),
                            onTap: () => setState(() {
                              _selected = protocol;
                              _visited.add(protocol);
                            }),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 12),
                              child: Column(
                                children: [
                                  Icon(
                                    protocol.icon,
                                    size: 19,
                                    color: protocol == _selected
                                        ? scheme.onPrimaryContainer
                                        : scheme.onSurfaceVariant,
                                  ),
                                  const SizedBox(height: 7),
                                  RotatedBox(
                                    quarterTurns: 3,
                                    child: Text(
                                      protocol.label,
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: protocol == _selected
                                            ? FontWeight.w800
                                            : FontWeight.w500,
                                        color: protocol == _selected
                                            ? scheme.onPrimaryContainer
                                            : scheme.onSurfaceVariant,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const VerticalDivider(width: 1),
          // 首次打开才创建，切换协议时保留连接、消息和输入内容。
          Expanded(
            child: IndexedStack(
              index: _selected.index,
              children: [
                for (final protocol in _Protocol.values)
                  if (!_visited.contains(protocol))
                    const SizedBox.shrink()
                  else
                    switch (protocol) {
                      _Protocol.socket => const SocketTool(),
                      _Protocol.webSocket => const WebSocketTool(),
                      _Protocol.mqtt => MqttTool(takeTopic: _takeTopic),
                    },
              ],
            ),
          ),
        ],
      ),
    );
  }
}

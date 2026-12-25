import 'dart:convert';

const sampleDeviceCode = 'V28841FE8EA00F4';
const deviceChannelAliases = {
  'up/telemetry': '遥测数据',
  'up/ack': '指令确认',
  'up/event': '事件上报',
  'up/state': '状态上报',
  'down/cmd': '指令下发',
  'down/config': '配置下发',
  'down/reply': '服务端回复',
};

final deviceChannelPaths = deviceChannelAliases.keys.toList(growable: false);

String defaultChannelAlias(String topic) {
  final device = mqttDeviceCode(topic);
  if (device == null || topic == 'device/$device') return '';
  return deviceChannelAliases[topic.substring('device/$device/'.length)] ?? '';
}

List<String> deviceChannels(String code) => [
  for (final path in deviceChannelPaths) 'device/${code.trim()}/$path',
];

List<String> splitMqttChannels(String input) => input
    .split(RegExp(r'[\s,，;；、]+'))
    .where((e) => e.isNotEmpty)
    .toSet()
    .toList();

String? channelError(String topic) {
  if (topic.isEmpty) return '频道不能为空';
  if (topic.contains('\u0000') || utf8.encode(topic).length > 65535) {
    return '频道含非法字符或超过 65535 字节';
  }
  final levels = topic.split('/');
  for (final (i, value) in levels.indexed) {
    if (value.contains('#') && (value != '#' || i != levels.length - 1) ||
        value.contains('+') && value != '+') {
      return '通配符 + 必须独占一级，# 只能独占最后一级';
    }
  }
  return null;
}

/// 设备上报间隔只统计实时上行消息，订阅时回放的保留消息没有新的上报时间。
String? mqttReportDevice(String topic, {required bool retained}) {
  if (retained) return null;
  final id = mqttDeviceCode(topic);
  if (id == null) return null;
  final prefix = 'device/$id/up/';
  return topic.startsWith(prefix) && topic.length > prefix.length ? id : null;
}

/// 只把明确指定的设备码计入设备数，通配符本身不是设备。
String? mqttDeviceCode(String topic) {
  if (!topic.startsWith('device/')) return null;
  final end = topic.indexOf('/', 7);
  final code = topic.substring(7, end < 0 ? topic.length : end);
  return code.isEmpty || code == '+' || code == '#' ? null : code;
}

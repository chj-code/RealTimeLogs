import 'dart:convert';

const sampleDeviceCode = 'V28841FE8EA00F4';
const deviceChannelPaths = [
  'up/telemetry',
  'up/ack',
  'up/event',
  'up/state',
  'down/cmd',
  'down/config',
  'down/reply',
];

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

/// 只把明确指定的设备码计入设备数，通配符本身不是设备。
String? mqttDeviceCode(String topic) {
  if (!topic.startsWith('device/')) return null;
  final end = topic.indexOf('/', 7);
  final code = topic.substring(7, end < 0 ? topic.length : end);
  return code.isEmpty || code == '+' || code == '#' ? null : code;
}

/// 一条设备日志（串口固件输出），独立于手机 App 日志体系。
class DeviceLogFrame {
  DeviceLogFrame({
    required this.seq,
    required this.time,
    required this.raw,
    required this.level,
    required this.tag,
    required this.text,
    required this.metrics,
    this.noiseBytes = 0,
    this.noiseHex = '',
    this.bytesHex = '',
  });

  final int seq;
  final String time;
  final String raw;
  final String level;
  final String tag;
  final String text;
  final Map<String, int> metrics;

  /// 噪声以 [XX] 十六进制呈现、其余文本正常解码的版本，供 UI 切换显示。
  final int noiseBytes;
  final String noiseHex;
  final String bytesHex;

  Map<String, dynamic> toJson() => {
    'seq': seq,
    'time': time,
    'raw': raw,
    'level': level,
    'tag': tag,
    'text': text,
    'metrics': metrics,
    if (noiseBytes > 0) 'noiseBytes': noiseBytes,
    'noiseHex': noiseHex,
    'bytesHex': bytesHex,
  };
}

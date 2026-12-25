import 'net_system.dart';

/// 延迟统计，供 Ping 与链路监测共用。
class LatencyStats {
  final samples = <double?>[];
  int sent = 0;
  int dnsErrors = 0, commandErrors = 0;
  int get attempts => sent + dnsErrors + commandErrors;
  String get errors => '采样 $attempts 次 · 解析失败 $dnsErrors · 命令失败 $commandErrors';
  void record(PingResult result) {
    if (result.resolutionFailed || result.commandFailed) {
      if (result.resolutionFailed) {
        dnsErrors++;
      } else {
        commandErrors++;
      }
      samples.add(null);
      if (samples.length > capacity) samples.removeAt(0);
      _previous = null;
      return;
    }
    add(result.ms);
  }

  int lost = 0;
  double? _previous;
  double? get last => samples.lastOrNull;
  double? min;
  double? max;
  double _sum = 0;
  double _jitterSum = 0;
  int _jitterCount = 0;

  void breakContinuity() => _previous = null;

  static const capacity = 600;

  void add(double? ms) {
    sent++;
    samples.add(ms);
    if (samples.length > capacity) samples.removeAt(0);
    if (ms == null) {
      lost++;
      return;
    }
    if (_previous != null) {
      _jitterSum += (ms - _previous!).abs();
      _jitterCount++;
    }
    _previous = ms;
    min = min == null ? ms : (ms < min! ? ms : min);
    max = max == null ? ms : (ms > max! ? ms : max);
    _sum += ms;
  }

  int get received => sent - lost;
  double? get avg => received == 0 ? null : _sum / received;
  double? get jitter => _jitterCount == 0 ? null : _jitterSum / _jitterCount;
  double get lossPercent => sent == 0 ? 0 : lost * 100 / sent;
}

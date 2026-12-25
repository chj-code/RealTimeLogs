/// 电脑端的通信设置，独立于设备固件。
class SerialProfile {
  const SerialProfile([
    this.baud = 115200,
    this.options = defaults,
    this.flashBaud = defaultFlashBaud,
    this.readBaud = defaultReadBaud,
  ]);

  static const defaultFlashBaud = 460800;
  static const defaultReadBaud = 460800;
  static const toolRates = {115200, 230400, 460800, 921600};

  static const defaults = {
    'bits': '8',
    'parity': 'N',
    'stops': '1',
    'flow': 'none',
    'encoding': 'utf-8',
  };
  static const allowed = {
    'bits': {'8', '7', '6', '5'},
    'parity': {'N', 'E', 'O'},
    'stops': {'1', '2'},
    'flow': {'none', 'hardware', 'software'},
    'encoding': {'utf-8', 'gbk'},
  };
  final int baud;
  final int flashBaud;
  final int readBaud;
  final Map<String, String> options;

  SerialProfile copyWith({int? baud, int? flashBaud, int? readBaud}) =>
      SerialProfile(
        baud ?? this.baud,
        options,
        flashBaud ?? this.flashBaud,
        readBaud ?? this.readBaud,
      );

  static SerialProfile? fromRequest(Map request) {
    final baud = request['baud'];
    final options = request['options'];
    if (baud is! int ||
        baud < 1 ||
        baud > 4000000 ||
        options is! Map ||
        options.length != allowed.length ||
        allowed.entries.any((e) => !e.value.contains(options[e.key]))) {
      return null;
    }
    return SerialProfile(baud, Map<String, String>.from(options));
  }

  factory SerialProfile.fromSaved(Map data) {
    final baud = data['baud'];
    final flashBaud = data['flashBaud'];
    final readBaud = data['readBaud'];
    final options = data['serialOptions'];
    return SerialProfile(
      baud is int && baud >= 1 && baud <= 4000000 ? baud : 115200,
      {
        ...defaults,
        if (options is Map)
          for (final entry in allowed.entries)
            if (entry.value.contains(options[entry.key]))
              entry.key: options[entry.key] as String,
      },
      flashBaud is int && toolRates.contains(flashBaud)
          ? flashBaud
          : defaultFlashBaud,
      readBaud is int && toolRates.contains(readBaud)
          ? readBaud
          : defaultReadBaud,
    );
  }

  Map<String, Object> toJson() => {
    'baud': baud,
    'flashBaud': flashBaud,
    'readBaud': readBaud,
    'serialOptions': options,
  };
}

class SerialProfiles {
  final _saved = <String, SerialProfile>{};
  String _key = '';
  String get key => _key;
  SerialProfile get current => _saved[_key] ?? const SerialProfile();

  void restore(Map data) {
    final profiles = data['serialProfiles'];
    if (profiles is Map) {
      for (final entry in profiles.entries) {
        if (entry.key is String && entry.value is Map) {
          _saved[entry.key as String] = SerialProfile.fromSaved(
            entry.value as Map,
          );
        }
      }
    } else {
      // 旧版本只存最后一次的设置，不能应用到所有新接入的设备。
      final port = data['port'];
      final key = port is String && port.isNotEmpty ? 'port:$port' : '';
      _saved[key] = SerialProfile.fromSaved(data);
    }
  }

  void select(String port, String? identity) {
    final fallback = 'port:$port';
    _key = port.isEmpty ? '' : identity ?? fallback;
    if (_key.isNotEmpty && _key != fallback) {
      final legacy = _saved.remove(fallback);
      if (legacy != null) _saved.putIfAbsent(_key, () => legacy);
    }
  }

  Map<String, Object> snapshot(SerialProfile? pending) => {
    for (final entry in _saved.entries) entry.key: entry.value.toJson(),
    if (pending != null) _key: pending.toJson(),
  };

  void commit(SerialProfile profile) => _saved[_key] = profile;
}

/// 自动重连只能跟随原来的 USB 设备。没有硬件标识时才按原串口名匹配。
class SerialReconnectTarget {
  const SerialReconnectTarget(this.port, this.identity);
  final String port;
  final String? identity;

  String? resolve(List<String> ports, Map<String, String> identities) {
    if (identity == null) {
      return ports.contains(port) && identities[port] == null ? port : null;
    }
    final matches = ports.where(
      (candidate) => identities[candidate] == identity,
    );
    return matches.length == 1 ? matches.first : null;
  }
}

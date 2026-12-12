import 'dart:io';

/// One advertised address, retaining its interface so users can choose on multi-NIC hosts.
class LanAddress {
  const LanAddress(this.address, this.interfaceName);

  final String address;
  final String interfaceName;

  String endpoint(int? port) => port == null ? address : '$address:$port';

  bool get isPrivate {
    final bytes = InternetAddress.tryParse(address)?.rawAddress;
    if (bytes == null || bytes.length != 4) return false;
    return bytes[0] == 10 ||
        (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
        (bytes[0] == 192 && bytes[1] == 168);
  }

  bool get isVirtual => RegExp(
    r'virtual|vethernet|vmware|virtualbox|vpn|tun\d*|tap\d*|tailscale|zerotier|hamachi|radmin|docker|wsl|utun|bridge',
    caseSensitive: false,
  ).hasMatch(interfaceName);

  int get _priority {
    if (address.startsWith('169.254.')) return 4;
    if (isVirtual) return 3;
    return isPrivate ? 0 : 1;
  }

  /// Heuristic preference, not a reachability/default-route determination.
  /// Keep VPN/public addresses available; never assume every LAN is 192.168.*.
  static List<LanAddress> sorted(Iterable<LanAddress> candidates) {
    final result =
        candidates.where((item) {
          final ip = InternetAddress.tryParse(item.address);
          return ip != null &&
              ip.type == InternetAddressType.IPv4 &&
              !ip.isLoopback &&
              item.address != '0.0.0.0';
        }).toList()..sort((a, b) {
          final priority = a._priority.compareTo(b._priority);
          if (priority != 0) return priority;
          final name = a.interfaceName.compareTo(b.interfaceName);
          return name != 0 ? name : a.address.compareTo(b.address);
        });
    final seen = <String>{};
    return result.where((item) => seen.add(item.address)).toList();
  }
}

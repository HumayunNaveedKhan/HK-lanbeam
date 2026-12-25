import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

const lanbeamPort = 47820;

class SeenPeer {
  SeenPeer(this.id, this.name, this.os, this.host, this.port);
  final String id;
  String name, os, host;
  int port;
  DateTime last = DateTime.now();
}

/// Private IPv4 addresses on real LAN interfaces (cellular and VPN excluded).
Future<List<InternetAddress>> lanAddresses() async {
  final skip = RegExp(
    r'^(rmnet|ccmni|pdp_ip|utun|tun|tap|ipsec|ppp|wg|awdl|llw|docker|veth|clat|v4-|vmware|virtualbox)',
    caseSensitive: false,
  );
  final ifs = await NetworkInterface.list(type: InternetAddressType.IPv4);
  return [
    for (final i in ifs)
      if (!skip.hasMatch(i.name))
        for (final a in i.addresses)
          if (isPrivate(a.rawAddress)) a,
  ];
}

bool isPrivate(List<int> b) =>
    b.length == 4 &&
    (b[0] == 10 ||
        (b[0] == 172 && b[1] >= 16 && b[1] < 32) ||
        (b[0] == 192 && b[1] == 168) ||
        (b[0] == 169 && b[1] == 254));

/// Finds other devices with unicast UDP probes across the local /24.
///
/// Unicast rather than mDNS or broadcast because iOS needs a special Apple
/// entitlement for multicast sockets and many routers filter multicast.
/// Discovery is only a hint: trust always comes from the pinned certificate.
class Discovery {
  Discovery({
    required this.id,
    required this.name,
    required this.tcpPort,
    required this.onChange,
    this.knownHosts = _none,
    this.udpPort = lanbeamPort,
  });
  static Iterable<(String, int)> _none() => const [];

  final String id;
  final String Function() name;
  final int Function() tcpPort;
  final void Function() onChange;
  final Iterable<(String, int)> Function() knownHosts;
  final int udpPort;
  final Map<String, SeenPeer> seen = {};
  RawDatagramSocket? _sock;
  final _timers = <Timer>[];
  bool _sweeping = false;

  Future<void> start() async {
    stop();
    await _open();
    _timers
      ..add(Timer.periodic(const Duration(seconds: 3), (_) => _tick()))
      ..add(Timer.periodic(const Duration(seconds: 15), (_) => sweep()));
    unawaited(sweep());
  }

  Future<void> _open() async {
    try {
      _sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, udpPort);
    } on SocketException {
      // Port taken: we can still probe others, they just can't probe us first.
      _sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    }
    final mine = _sock!;
    // Windows reports a probe to a device without the app as a socket error,
    // so reopen the socket if that ever ends it.
    void lost() {
      if (!identical(_sock, mine)) return;
      _sock = null;
      mine.close();
      Timer(const Duration(milliseconds: 200), () {
        if (_sock == null && _timers.isNotEmpty) unawaited(_open());
      });
    }

    mine.listen(_onEvent, onError: (_) => lost(), onDone: lost);
  }

  void stop() {
    for (final t in _timers) {
      t.cancel();
    }
    _timers.clear();
    _sock?.close();
    _sock = null;
  }

  Uint8List _msg(bool reply) => utf8.encode(
    jsonEncode({
      'lb': 1,
      'id': id,
      'n': name(),
      'os': Platform.operatingSystem,
      'p': tcpPort(),
      'r': reply,
    }),
  );

  void _send(List<int> m, InternetAddress a, int port) {
    try {
      _sock?.send(m, a, port);
    } catch (_) {} // no route, or local-network permission not granted yet
  }

  void _tick() {
    final now = DateTime.now();
    final before = seen.length;
    seen.removeWhere((_, p) => now.difference(p.last).inSeconds > 12);
    if (seen.length != before) onChange();
    final m = _msg(false);
    final hosts = {
      for (final p in seen.values) p.host,
      for (final (h, _) in knownHosts()) h,
    };
    for (final h in hosts) {
      final a = InternetAddress.tryParse(h);
      if (a != null) _send(m, a, udpPort);
    }
  }

  Future<void> sweep() async {
    if (_sweeping) return;
    _sweeping = true;
    try {
      final m = _msg(false);
      for (final a in await lanAddresses()) {
        final b = a.rawAddress;
        for (var i = 1; i < 255; i++) {
          if (i == b[3]) continue;
          _send(
            m,
            InternetAddress.fromRawAddress(
              Uint8List.fromList([b[0], b[1], b[2], i]),
            ),
            udpPort,
          );
          // Paced so the ARP burst does not disturb a running transfer.
          if (i % 16 == 0)
            await Future.delayed(const Duration(milliseconds: 15));
        }
      }
    } finally {
      _sweeping = false;
    }
  }

  void _onEvent(RawSocketEvent e) {
    if (e != RawSocketEvent.read) return;
    for (var d = _sock?.receive(); d != null; d = _sock?.receive()) {
      if (d.data.length > 1024) continue;
      try {
        final j = jsonDecode(utf8.decode(d.data)) as Map<String, dynamic>;
        final pid = j['id'] as String;
        final port = j['p'] as int;
        if (j['lb'] != 1 ||
            pid == id ||
            !RegExp(r'^[0-9a-f]{64}$').hasMatch(pid) ||
            port < 1 ||
            port > 65535) {
          continue;
        }
        if (j['r'] != true) _send(_msg(true), d.address, d.port);
        _saw(pid, clipName(j['n']), clipName(j['os']), d.address.address, port);
      } catch (_) {}
    }
  }

  void _saw(String pid, String n, String os, String host, int port) {
    final p = seen[pid];
    final now = DateTime.now();
    if (p == null) {
      if (seen.length >= 200) return;
      seen[pid] = SeenPeer(pid, n, os, host, port);
      onChange();
      return;
    }
    // Keep a working address when a device answers on both cable and Wi-Fi.
    if (p.host != host && now.difference(p.last).inSeconds < 7) return;
    final changed = p.name != n || p.host != host || p.port != port;
    p
      ..name = n
      ..os = os
      ..host = host
      ..port = port
      ..last = now;
    if (changed) onChange();
  }
}

/// Makes a device name from the network safe to display.
String clipName(Object? s) {
  final t = '$s'.replaceAll(
    RegExp(r'[\x00-\x1f\u202a-\u202e\u2066-\u2069]'),
    '',
  );
  return t.length > 40 ? t.substring(0, 40) : t;
}

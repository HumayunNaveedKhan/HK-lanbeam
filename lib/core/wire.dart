import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'util.dart';

class WireError implements Exception {
  WireError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Length-prefixed JSON messages over the TLS 1.3 control connection.
class Channel {
  Channel(this.socket) {
    socket.setOption(SocketOption.tcpNoDelay, true);
    unawaited(socket.done.then((_) {}, onError: (_) {}));
    _sub = socket.listen(
      _onData,
      onError: (Object e) => _finish(e),
      onDone: () => _finish(null),
      cancelOnError: true,
    );
  }

  final SecureSocket socket;
  late final StreamSubscription<Uint8List> _sub;

  /// Small until the peer has proved who it is, so a stranger on the network
  /// cannot make us buffer much.
  int maxFrame = 4096;
  final _buf = BytesBuilder(copy: false);
  int? _need;
  final _queue = <Map<String, dynamic>>[];
  Completer<Map<String, dynamic>>? _waiter;
  bool closed = false;
  final _done = Completer<void>();
  Future<void> get done => _done.future;

  void _onData(Uint8List d) {
    _buf.add(d);
    while (!closed) {
      if (_need == null) {
        if (_buf.length < 4) return;
        final b = _buf.takeBytes();
        _need = ByteData.sublistView(b).getUint32(0);
        _buf.add(Uint8List.sublistView(b, 4));
        if (_need! > maxFrame) return _finish(WireError('Message too large'));
      }
      if (_buf.length < _need!) return;
      final b = _buf.takeBytes();
      final body = Uint8List.sublistView(b, 0, _need!);
      _buf.add(Uint8List.sublistView(b, _need!));
      _need = null;
      try {
        final m = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
        final w = _waiter;
        if (w != null) {
          _waiter = null;
          w.complete(m);
        } else {
          _queue.add(m);
        }
      } catch (_) {
        return _finish(WireError('Malformed message'));
      }
    }
  }

  void _finish(Object? e) {
    if (closed) return;
    closed = true;
    _done.complete();
    _sub.cancel();
    socket.destroy();
    _waiter?.completeError(e ?? WireError('Connection closed'));
    _waiter = null;
  }

  void send(Map<String, dynamic> m) {
    if (closed) return;
    final b = utf8.encode(jsonEncode(m));
    final f = Uint8List(4 + b.length);
    ByteData.sublistView(f).setUint32(0, b.length);
    f.setAll(4, b);
    try {
      socket.add(f);
    } catch (_) {}
  }

  Future<Map<String, dynamic>> next({Duration? timeout}) {
    if (_queue.isNotEmpty) return Future.value(_queue.removeAt(0));
    if (closed) return Future.error(WireError('Connection closed'));
    final w = _waiter = Completer();
    if (timeout == null) return w.future;
    return w.future.timeout(
      timeout,
      onTimeout: () {
        _waiter = null;
        _finish(null);
        throw WireError('No answer from the other device');
      },
    );
  }

  Future<void>? _closing;

  /// Sends what is queued, then half-closes and keeps reading until the peer
  /// hangs up. Destroying the socket with unread input would make TCP send a
  /// reset, which can discard our last message before the peer reads it.
  Future<void> close() => _closing ??= () async {
    if (closed) return;
    const limit = Duration(seconds: 2);
    try {
      await socket.flush().timeout(limit);
      unawaited(socket.close().then((_) {}, onError: (_) {}));
      await done.timeout(limit);
    } catch (_) {}
    _finish(null);
  }();

  void destroy() => _finish(null);
}

/// Opens a TLS connection. If [pin] is given, the certificate must match it
/// exactly; otherwise (pairing) the caller must verify the fingerprint by code.
Future<(Channel, String)> dial(String host, int port, {String? pin}) async {
  String? seen;
  final s = await SecureSocket.connect(
    host,
    port,
    context: SecurityContext(withTrustedRoots: false)
      ..minimumTlsProtocolVersion = TlsProtocolVersion.tls1_3,
    onBadCertificate: (c) {
      seen = hex(sha256(c.der));
      return pin == null || seen == pin;
    },
    timeout: const Duration(seconds: 6),
  );
  final cert = s.peerCertificate;
  final fp = cert == null ? null : hex(sha256(cert.der));
  if (fp == null || (pin != null && fp != pin)) {
    s.destroy();
    throw WireError('This is not the paired device');
  }
  return (Channel(s), fp);
}

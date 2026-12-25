import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:webcrypto/webcrypto.dart' show AesGcmSecretKey;

import 'storage.dart';
import 'util.dart';

/// Bulk data path. Each stream runs in its own isolate with its own TCP
/// connection. Frames are `u32 chunk index | u32 sealed length | AES-256-GCM`,
/// with the 8 header bytes authenticated as additional data.
///
/// Dart's TLS filter handles about 4 KB per read event and tops out near
/// 100 MB/s; sealing 2 MiB chunks natively is roughly 15x cheaper. Keys are
/// only ever exchanged inside the pinned TLS 1.3 control channel.
const chunkSize = 2 * 1024 * 1024;
const tagLen = 16;
const streams = 4;

/// Maps a transfer-wide chunk index to a file and offset.
class ChunkMap {
  ChunkMap(this.sizes) {
    var n = 0;
    for (final s in sizes) {
      _starts.add(n);
      n += (s + chunkSize - 1) ~/ chunkSize;
    }
    total = n;
  }
  final List<int> sizes;
  final _starts = <int>[];
  late final int total;

  (int file, int offset, int len) locate(int i) {
    if (i < 0 || i >= total) throw RangeError.index(i, sizes);
    var lo = 0, hi = _starts.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (_starts[mid] <= i) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    final off = (i - _starts[lo]) * chunkSize;
    final left = sizes[lo] - off;
    return (lo, off, left < chunkSize ? left : chunkSize);
  }
}

typedef FileLoc = (String? path, int? fd);

class _Files {
  _Files(this.locs, this.write);
  final List<FileLoc> locs;
  final bool write;
  final _open = <int, RandomIO>{};

  RandomIO operator [](int i) {
    final hit = _open.remove(i);
    if (hit != null) return _open[i] = hit; // most recently used goes last
    // iOS allows 256 open files per process, so keep only a few per stream.
    if (_open.length >= 8) _open.remove(_open.keys.first)!.close();
    return _open[i] = RandomIO.open(
      path: locs[i].$1,
      fd: locs[i].$2,
      write: write,
    );
  }

  void close() {
    for (final f in _open.values) {
      f.close();
    }
    _open.clear();
  }
}

class _Nonce {
  final _b = ByteData(12);
  int _n = 0;
  Uint8List next() {
    _b.setUint64(4, _n++);
    return _b.buffer.asUint8List();
  }
}

// Messages from a worker to its owner.
class WReady {
  WReady(this.ctl, this.port);
  final SendPort ctl;
  final int port; // receivers only
}

class WNext {}

class WAck {
  WAck(this.chunk);
  final int chunk;
}

class WFail {
  WFail(this.message, {required this.fatal});
  final String message;
  final bool fatal; // a file problem, not a network problem
}

class Worker {
  Worker._(this._isolate, this._rx);
  final Isolate _isolate;
  final ReceivePort _rx;
  SendPort? ctl;
  final inflight = <int>{};
  final _gone = Completer<void>();
  bool stopping = false;

  static Future<Worker> spawnSender({
    required String host,
    required int port,
    required Uint8List tid,
    required Uint8List key,
    required List<FileLoc> files,
    required List<int> sizes,
    required void Function(Worker, Object) onMsg,
  }) => _spawn(_senderMain, (host, port, tid, key, files, sizes), onMsg);

  static Future<Worker> spawnReceiver({
    required String from,
    required Uint8List tid,
    required Uint8List key,
    required List<FileLoc> files,
    required List<int> sizes,
    required void Function(Worker, Object) onMsg,
  }) => _spawn(_receiverMain, (from, tid, key, files, sizes), onMsg);

  static Future<Worker> _spawn<T>(
    void Function((SendPort, T)) entry,
    T cfg,
    void Function(Worker, Object) onMsg,
  ) async {
    final rx = ReceivePort();
    final iso = await Isolate.spawn(entry, (
      rx.sendPort,
      cfg,
    ), onExit: rx.sendPort);
    final w = Worker._(iso, rx);
    rx.listen((m) {
      if (m == null) {
        rx.close();
        if (!w._gone.isCompleted) w._gone.complete();
        return;
      }
      if (m is WReady) w.ctl = m.ctl;
      if (w.stopping) {
        w.ctl?.send('stop');
      } else {
        onMsg(w, m);
      }
    });
    return w;
  }

  void give(int? chunk) => ctl?.send(chunk ?? -1);

  /// Resolves once the isolate has closed its files and exited.
  Future<void> stop() async {
    if (_gone.isCompleted) return;
    stopping = true;
    ctl?.send('stop');
    await _gone.future.timeout(
      const Duration(seconds: 3),
      onTimeout: () {
        _isolate.kill(priority: Isolate.immediate);
        _rx.close();
      },
    );
  }
}

String _msg(Object e) =>
    e is FileSystemException ? (e.osError?.message ?? e.message) : e.toString();

void _senderMain(
  (SendPort, (String, int, Uint8List, Uint8List, List<FileLoc>, List<int>)) a,
) {
  final (out, (host, port, tid, key, locs, sizes)) = a;
  final inbox = ReceivePort();
  final files = _Files(locs, false);
  Socket? sock;
  Completer<int>? waiter;
  var over = false;

  void exit() {
    if (over) return;
    over = true;
    sock?.destroy();
    files.close();
    inbox.close();
  }

  void fail(Object e, {required bool fatal}) {
    if (over) return;
    out.send(WFail(_msg(e), fatal: fatal));
    exit();
  }

  inbox.listen((m) {
    if (m == 'stop') {
      exit();
      Isolate.exit();
    }
    waiter?.complete(m as int);
    waiter = null;
  });

  runZonedGuarded(() async {
    final s = sock = await Socket.connect(
      host,
      port,
      timeout: const Duration(seconds: 6),
    );
    if (over) return s.destroy();
    // The receiver never writes here, so any event means the stream died.
    s.listen(
      (_) {},
      onError: (Object e) => fail(e, fatal: false),
      onDone: () => fail('closed', fatal: false),
    );
    final map = ChunkMap(sizes);
    final salt = randomBytes(16);
    final aes = await AesGcmSecretKey.importRawKey(dataConnKey(key, tid, salt));
    final nonce = _Nonce();
    out.send(WReady(inbox.sendPort, 0));

    Stream<List<int>> body() async* {
      yield tid;
      yield salt;
      while (true) {
        final w = waiter = Completer<int>();
        out.send(WNext());
        final i = await w.future;
        if (i < 0) return;
        final (f, off, len) = map.locate(i);
        final plain = Uint8List(len);
        try {
          files[f].readAt(plain, off);
        } catch (e) {
          fail(e, fatal: true);
          return;
        }
        final h = Uint8List(8);
        ByteData.sublistView(h)
          ..setUint32(0, i)
          ..setUint32(4, len + tagLen);
        yield h;
        yield await aes.encryptBytes(plain, nonce.next(), additionalData: h);
      }
    }

    await s.addStream(body());
    await s.flush();
  }, (e, _) => fail(e, fatal: false));
}

void _receiverMain(
  (SendPort, (String, Uint8List, Uint8List, List<FileLoc>, List<int>)) a,
) {
  final (out, (from, tid, key, locs, sizes)) = a;
  final inbox = ReceivePort();
  final files = _Files(locs, true);
  final map = ChunkMap(sizes);
  final conns = <Socket>{};
  ServerSocket? server;
  var over = false;

  void exit() {
    if (over) return;
    over = true;
    server?.close();
    for (final c in conns.toList()) {
      c.destroy();
    }
    files.close();
    inbox.close();
  }

  inbox.listen((m) {
    exit();
    Isolate.exit();
  });

  Future<void> serve(Socket s) async {
    if (s.remoteAddress.address != from || conns.length >= 4) {
      return s.destroy();
    }
    conns.add(s);
    // Strangers get 10 s to produce one valid sealed chunk.
    var proven = false;
    final guard = Timer(const Duration(seconds: 10), () {
      if (!proven) s.destroy();
    });
    unawaited(s.done.then((_) {}, onError: (_) {}));
    try {
      final hello = Uint8List(32), head = Uint8List(8);
      final body = Uint8List(chunkSize + tagLen);
      final nonce = _Nonce();
      AesGcmSecretKey? aes;
      Uint8List into = hello;
      var got = 0, idx = 0;
      await for (final d in s) {
        for (var p = 0; p < d.length;) {
          final n = into.length - got < d.length - p
              ? into.length - got
              : d.length - p;
          into.setRange(got, got + n, d, p);
          got += n;
          p += n;
          if (got < into.length) break;
          got = 0;
          if (aes == null) {
            if (!constEq(Uint8List.sublistView(hello, 0, 16), tid)) return;
            aes = await AesGcmSecretKey.importRawKey(
              dataConnKey(key, tid, Uint8List.sublistView(hello, 16)),
            );
            into = head;
          } else if (identical(into, head)) {
            final h = ByteData.sublistView(head);
            idx = h.getUint32(0);
            if (idx >= map.total) return;
            // The length is dictated by the offer, never by the sender.
            if (h.getUint32(4) != map.locate(idx).$3 + tagLen) return;
            into = Uint8List.sublistView(body, 0, h.getUint32(4));
          } else {
            final Uint8List plain;
            try {
              plain = await aes.decryptBytes(
                into,
                nonce.next(),
                additionalData: head,
              );
            } catch (_) {
              return; // forged or corrupted: drop the connection
            }
            if (over) return;
            proven = true;
            final (f, off, _) = map.locate(idx);
            try {
              files[f].writeAt(plain, off);
            } catch (e) {
              out.send(WFail(_msg(e), fatal: true));
              return;
            }
            out.send(WAck(idx));
            into = head;
          }
        }
      }
    } catch (_) {
      // Network error: the sender re-sends whatever was not acknowledged.
    } finally {
      guard.cancel();
      conns.remove(s);
      s.destroy();
    }
  }

  runZonedGuarded(() async {
    final sv = server = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
    if (over) {
      await sv.close();
      return;
    }
    sv.listen(serve, onError: (_) {});
    out.send(WReady(inbox.sendPort, sv.port));
  }, (e, _) => out.send(WFail(_msg(e), fatal: true)));
}

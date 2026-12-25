import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'discovery.dart';
import 'storage.dart';
import 'store.dart';
import 'util.dart';
import 'wire.dart';
import 'workers.dart';

/// A question for the user. [closed] fires if the other side gives up first.
class Prompt {
  Prompt(this.closed);
  final Future<void> closed;
  final _answer = Completer<bool>();
  bool get answered => _answer.isCompleted;
  void answer(bool yes) {
    if (!_answer.isCompleted) _answer.complete(yes);
  }
}

class PairPrompt extends Prompt {
  PairPrompt(this.name, this.os, this.code, super.closed);
  final String name, os, code;
}

class OfferPrompt extends Prompt {
  OfferPrompt(this.peer, this.names, this.total, super.closed);
  final TrustedPeer peer;
  final List<String> names;
  final int total;
}

enum TState { waiting, active, reconnecting, done, declined, cancelled, failed }

class Transfer {
  Transfer(this.incoming, this.peerName, this.names, this.total);
  final bool incoming;
  final String peerName;
  final List<String> names;
  final int total;
  int bytes = 0;
  TState state = TState.waiting;
  String? error;
  List<String> saved = [];
  final _clock = Stopwatch();
  final _samples = ListQueue<(int, int)>();
  Future<void> Function()? _onCancel;

  bool get running => state.index <= TState.reconnecting.index;
  double get progress => total == 0 ? (running ? 0 : 1) : bytes / total;

  void _active() {
    state = TState.active;
    _clock.start();
  }

  void _add(int n) {
    bytes += n;
    final now = _clock.elapsedMilliseconds;
    _samples.add((now, bytes));
    while (_samples.length > 2 && now - _samples.first.$1 > 2000) {
      _samples.removeFirst();
    }
  }

  void _end(TState s, [String? why]) {
    if (!running) return;
    state = s;
    error = why;
    _clock.stop();
  }

  /// Bytes per second over the last two seconds.
  double get speed {
    if (state != TState.active || _samples.length < 2) return 0;
    final dt = _clock.elapsedMilliseconds - _samples.first.$1;
    return dt <= 0 ? 0 : (bytes - _samples.first.$2) * 1000 / dt;
  }

  double get averageSpeed => _clock.elapsedMilliseconds == 0
      ? 0
      : bytes * 1000 / _clock.elapsedMilliseconds;

  Future<void> cancel() async => _onCancel?.call();
}

class _Fatal implements Exception {
  _Fatal(this.state, this.message);
  final TState state;
  final String? message;
}

class _Incoming {
  _Incoming(this.peer, this.tid, this.sizes, this.from, this.t)
    : map = ChunkMap(sizes);
  final TrustedPeer peer;
  final Uint8List tid;
  final List<int> sizes;
  String from;
  final Transfer t;
  final ChunkMap map;
  final Uint8List key = randomBytes(32);
  late final Uint8List have = Uint8List((map.total + 7) >> 3);
  int count = 0;
  List<TargetFile> targets = [];
  List<Worker> workers = [];
  Channel? ch;
  bool over = false;
  int idleTicks = 0;
  Timer? idle;
}

class Node {
  Node({
    required this.store,
    required this.targets,
    required this.onPair,
    required this.onOffer,
    required this.onText,
    required this.onChange,
    this.port = lanbeamPort,
    int udpPort = lanbeamPort,
  }) {
    discovery = Discovery(
      id: store.id,
      name: () => store.name,
      tcpPort: () => boundPort,
      onChange: _seenChanged,
      knownHosts: () => [
        for (final p in store.peers.values)
          if (p.lastHost != null) (p.lastHost!, p.lastPort ?? lanbeamPort),
      ],
      udpPort: udpPort,
    );
  }

  final Store store;
  final TargetFactory targets;
  final void Function(PairPrompt) onPair;
  final void Function(OfferPrompt) onOffer;
  final void Function(TrustedPeer, String) onText;
  final void Function() onChange;
  final int port;
  late final Discovery discovery;
  final List<Transfer> transfers = [];
  final _incoming = <String, _Incoming>{};
  SecureServerSocket? _server;
  int boundPort = 0;
  int _strangers = 0;
  bool _pairing = false;
  Future<void> _starting = Future.value();

  Future<void> start() => _starting = _starting.then((_) => _start());

  /// Also called when iOS wakes the app, because suspended apps lose sockets.
  Future<void> _start() async {
    await _server?.close();
    final ctx = store.serverContext();
    try {
      _server = await SecureServerSocket.bind(
        InternetAddress.anyIPv4,
        port,
        ctx,
      );
    } on SocketException {
      _server = await SecureServerSocket.bind(InternetAddress.anyIPv4, 0, ctx);
    }
    boundPort = _server!.port;
    _server!.listen(_accept, onError: (_) {}); // failed handshakes land here
    await discovery.start();
  }

  Future<void> stop() async {
    discovery.stop();
    await _server?.close();
    _server = null;
    for (final t in transfers.toList()) {
      if (t.running) await t.cancel();
    }
  }

  void _seenChanged() {
    for (final p in discovery.seen.values) {
      final t = store.peers[p.id];
      if (t != null && (t.lastHost != p.host || t.lastPort != p.port)) {
        t
          ..lastHost = p.host
          ..lastPort = p.port;
        unawaited(store.save());
      }
    }
    onChange();
  }

  Future<void> forget(String id) async {
    store.peers.remove(id);
    await store.save();
    onChange();
  }

  /// Test hook: abruptly kills every link of the incoming transfers.
  void debugDropLinks() {
    for (final s in _incoming.values) {
      s.ch?.destroy();
      for (final w in s.workers) {
        unawaited(w.stop());
      }
    }
  }

  // ---------------------------------------------------------------- server

  Future<void> _accept(SecureSocket s) async {
    if (_strangers >= 16) return s.destroy();
    _strangers++;
    var counted = true;
    void known() {
      if (counted) _strangers--;
      counted = false;
    }

    final ch = Channel(s);
    final from = s.remoteAddress.address;
    try {
      final nonce = randomBytes(32);
      ch.send({'t': 'hi', 'v': 1, 'nonce': base64Encode(nonce)});
      final m = await ch.next(timeout: const Duration(seconds: 10));
      if (m['t'] == 'pair') {
        await _answerPair(ch, m);
        return;
      }
      if (m['t'] != 'hello') throw WireError('Unexpected message');
      final peer = store.peers[m['id']];
      if (peer == null ||
          !constEq(
            base64Decode(m['proof']),
            authProof(peer.key, peer.id, store.id, nonce),
          )) {
        ch.send({'t': 'err', 'm': 'unpaired'});
        await ch.close();
        return;
      }
      known();
      ch.maxFrame = 8 << 20;
      ch.send({'t': 'welcome'});
      final r = await ch.next(timeout: const Duration(seconds: 30));
      switch (r['t']) {
        case 'text':
          onText(peer, r['text'] as String);
          ch.send({'t': 'done'});
          await ch.close();
        case 'offer':
          await _answerOffer(ch, peer, from, r);
        case 'resume':
          await _answerResume(ch, peer, from, r);
        default:
          throw WireError('Unexpected message');
      }
    } catch (_) {
      ch.destroy();
    } finally {
      known();
    }
  }

  // --------------------------------------------------------------- pairing

  static bool _validId(Object? s) =>
      s is String && RegExp(r'^[0-9a-f]{64}$').hasMatch(s);

  Future<bool> _ask(Prompt p, void Function() show) {
    show();
    p.closed.then((_) => p.answer(false));
    return p._answer.future.timeout(
      const Duration(minutes: 3),
      onTimeout: () {
        p.answer(false);
        return false;
      },
    );
  }

  Future<void> _answerPair(Channel ch, Map<String, dynamic> m) async {
    if (_pairing) {
      ch.send({'t': 'err', 'm': 'busy'});
      return ch.close();
    }
    _pairing = true;
    try {
      final idA = m['id'];
      if (!_validId(idA) || idA == store.id) throw WireError('Bad id');
      final commit = base64Decode(m['commit']);
      final nonceB = randomBytes(32);
      ch.send({
        't': 'pair2',
        'nonce': base64Encode(nonceB),
        'name': store.name,
        'os': Platform.operatingSystem,
      });
      final rv = await ch.next(timeout: const Duration(seconds: 10));
      final nonceA = base64Decode(rv['nonce']);
      if (nonceA.length != 32 || !constEq(commit, pairCommit(idA, nonceA))) {
        throw WireError('Pairing check failed');
      }
      final name = clipName(m['name']), os = clipName(m['os']);
      final p = PairPrompt(
        name,
        os,
        pairCode(idA, store.id, nonceA, nonceB),
        ch.done,
      );
      if (!await _ask(p, () => onPair(p))) return ch.destroy();
      final ok = await ch.next(timeout: const Duration(minutes: 3));
      final key = base64Decode(ok['key']);
      if (ok['t'] != 'ok' || key.length != 32) throw WireError('Bad key');
      store.peers[idA] = TrustedPeer(idA, name, os, key);
      await store.save();
      ch.send({'t': 'ok'});
      await ch.close();
      _seenChanged();
    } finally {
      _pairing = false;
    }
  }

  /// Pairs with a device at [host]. Returns the new peer, or throws.
  Future<TrustedPeer> pair(String host, int port) async {
    if (_pairing) throw WireError('Already pairing');
    _pairing = true;
    Channel? ch;
    try {
      final String idB;
      (ch, idB) = await dial(host, port);
      const quick = Duration(seconds: 10);
      if ((await ch.next(timeout: quick))['t'] != 'hi') {
        throw WireError('Not a LANBeam device');
      }
      if (idB == store.id) throw WireError('That is this device');
      final nonceA = randomBytes(32);
      ch.send({
        't': 'pair',
        'id': store.id,
        'name': store.name,
        'os': Platform.operatingSystem,
        'commit': base64Encode(pairCommit(store.id, nonceA)),
      });
      final r = await ch.next(timeout: quick);
      if (r['t'] == 'err') throw WireError('The other device is busy pairing');
      final nonceB = base64Decode(r['nonce']);
      if (nonceB.length != 32) throw WireError('Pairing check failed');
      ch.send({'t': 'reveal', 'nonce': base64Encode(nonceA)});
      final p = PairPrompt(
        clipName(r['name']),
        clipName(r['os']),
        pairCode(store.id, idB, nonceA, nonceB),
        ch.done,
      );
      if (!await _ask(p, () => onPair(p))) throw WireError('Pairing cancelled');
      final key = randomBytes(32);
      // Safe to send now: the user confirmed this TLS session's certificate.
      ch.send({'t': 'ok', 'key': base64Encode(key)});
      final ok = await ch
          .next(timeout: const Duration(minutes: 3))
          .catchError((_) => throw WireError('The other device declined'));
      if (ok['t'] != 'ok') throw WireError('The other device declined');
      final peer = store.peers[idB] = TrustedPeer(idB, p.name, p.os, key)
        ..lastHost = host
        ..lastPort = port;
      await store.save();
      await ch.close();
      onChange();
      return peer;
    } finally {
      ch?.destroy();
      _pairing = false;
    }
  }

  // ---------------------------------------------------------------- client

  Future<(Channel, String)> _open(TrustedPeer peer) async {
    final seen = discovery.seen[peer.id];
    final host = seen?.host ?? peer.lastHost;
    final port = seen?.port ?? peer.lastPort;
    if (host == null || port == null) throw WireError('Device not found');
    final (ch, _) = await dial(host, port, pin: peer.id);
    try {
      const quick = Duration(seconds: 10);
      final hi = await ch.next(timeout: quick);
      ch.send({
        't': 'hello',
        'id': store.id,
        'proof': base64Encode(
          authProof(peer.key, store.id, peer.id, base64Decode(hi['nonce'])),
        ),
      });
      final w = await ch.next(timeout: quick);
      if (w['t'] != 'welcome') {
        throw _Fatal(TState.failed, 'Not paired any more. Pair again.');
      }
      ch.maxFrame = 8 << 20;
      return (ch, host);
    } catch (_) {
      ch.destroy();
      rethrow;
    }
  }

  Future<void> sendText(TrustedPeer peer, String text) async {
    if (utf8.encode(text).length > 2 << 20) {
      throw WireError('Text is over 2 MB. Send it as a file.');
    }
    try {
      final (ch, _) = await _open(peer);
      ch.send({'t': 'text', 'text': text});
      await ch.next(timeout: const Duration(seconds: 15));
      await ch.close();
    } on _Fatal catch (e) {
      throw WireError(e.message ?? 'Failed');
    }
  }

  /// Starts sending; watch the returned [Transfer]. [finished] completes when
  /// it ends, whatever the outcome.
  (Transfer, Future<void> finished) sendFiles(
    TrustedPeer peer,
    List<SourceFile> files,
  ) {
    final t = Transfer(false, peer.name, [
      for (final f in files) f.name,
    ], files.fold(0, (a, f) => a + f.size));
    transfers.insert(0, t);
    onChange();
    return (t, _runSend(peer, files, t));
  }

  Future<void> _runSend(
    TrustedPeer peer,
    List<SourceFile> files,
    Transfer t,
  ) async {
    final sizes = [for (final f in files) f.size];
    final locs = [for (final f in files) (f.path, f.fd)];
    final map = ChunkMap(sizes);
    final have = Uint8List((map.total + 7) >> 3);
    final tid = randomBytes(16);
    Channel? ch;
    t._onCancel = () async {
      t._end(TState.cancelled);
      ch?.send({'t': 'cancel'});
      await ch?.close();
      onChange();
    };
    void check() {
      if (!t.running) throw _Fatal(TState.cancelled, null);
    }

    try {
      String host;
      (ch, host) = await _open(peer);
      check();
      ch.send({
        't': 'offer',
        'tid': base64Encode(tid),
        'files': [
          for (final f in files) [f.name, f.size],
        ],
      });
      var a = await ch.next(timeout: const Duration(minutes: 4));
      check();
      if (a['t'] == 'reject') throw _Fatal(TState.declined, null);
      if (a['t'] != 'accept') throw _Fatal(TState.failed, a['m']);
      final key = base64Decode(a['key']);
      var tries = 0;
      while (true) {
        t._active();
        onChange();
        final before = t.bytes;
        final ports = (a['ports'] as List).cast<int>();
        if (await _pump(
          ch!,
          host,
          ports,
          tid,
          key,
          locs,
          sizes,
          map,
          have,
          t,
        )) {
          break;
        }
        // Control link lost: reconnect and continue from the missing chunks.
        // Attempts are counted, not timed, so an iPhone that was asleep for
        // five minutes still gets its retries after waking.
        if (t.bytes > before) tries = 0;
        t.state = TState.reconnecting;
        onChange();
        while (true) {
          check();
          if (++tries > 30) throw _Fatal(TState.failed, 'Connection lost');
          try {
            (ch, host) = await _open(peer);
            check();
            ch.send({'t': 'resume', 'tid': base64Encode(tid)});
            a = await ch.next(timeout: const Duration(seconds: 15));
            break;
          } on _Fatal {
            rethrow;
          } catch (_) {
            await Future.delayed(const Duration(seconds: 2));
          }
        }
        if (a['t'] == 'done') break;
        if (a['t'] != 'accept') throw _Fatal(TState.failed, a['m']);
        final got = base64Decode(a['have']);
        if (got.length != have.length) throw _Fatal(TState.failed, 'Bad state');
        for (var i = 0; i < map.total; i++) {
          if (_bit(got, i) && !_bit(have, i)) t._add(map.locate(i).$3);
        }
        have.setAll(0, got);
      }
      t.bytes = t.total;
      t._end(TState.done);
      await ch.close();
    } on _Fatal catch (e) {
      t._end(e.state, e.message);
      await ch?.close();
    } catch (e) {
      t._end(TState.failed, _friendly(e));
      ch?.destroy();
    }
    onChange();
  }

  static String _friendly(Object e) => switch (e) {
    WireError() => e.message,
    HandshakeException() => 'The device identity does not match. Pair again.',
    SocketException() => 'Could not reach the device',
    _ => '$e',
  };

  static bool _bit(Uint8List b, int i) => b[i >> 3] & (1 << (i & 7)) != 0;
  static void _setBit(Uint8List b, int i) => b[i >> 3] |= 1 << (i & 7);

  /// Sends the missing chunks. True when the receiver reports completion,
  /// false when the control link dropped and the transfer should resume.
  Future<bool> _pump(
    Channel ch,
    String host,
    List<int> ports,
    Uint8List tid,
    Uint8List key,
    List<FileLoc> locs,
    List<int> sizes,
    ChunkMap map,
    Uint8List have,
    Transfer t,
  ) async {
    final queue = Queue<int>.of([
      for (var i = 0; i < map.total; i++)
        if (!_bit(have, i)) i,
    ]);
    var missing = queue.length;
    final idle = <Worker>{};
    final workers = <Worker>{};
    var over = false;
    _Fatal? fatal;
    var lastAck = Stopwatch()..start();

    void feed(Worker w) {
      if (queue.isEmpty) {
        idle.add(w); // stays connected in case a chunk has to be re-sent
        return;
      }
      final i = queue.removeFirst();
      w.inflight.add(i);
      w.give(i);
    }

    late Future<void> Function(int) spawn;
    void onMsg(Worker w, int port, Object m) {
      if (over) return;
      if (m is WNext) {
        feed(w);
      } else if (m is WFail) {
        workers.remove(w);
        idle.remove(w);
        unawaited(w.stop());
        if (m.fatal) {
          fatal = _Fatal(TState.failed, m.message);
          ch.send({'t': 'cancel', 'm': 'The sender could not read the file'});
          unawaited(ch.close());
          return;
        }
        for (final i in w.inflight.toList()..sort((a, b) => b - a)) {
          if (!_bit(have, i)) queue.addFirst(i);
        }
        for (final x in idle.toList()) {
          if (queue.isEmpty) break;
          idle.remove(x);
          feed(x);
        }
        Timer(const Duration(milliseconds: 500), () {
          if (!over && missing > 0) unawaited(spawn(port));
        });
      }
    }

    spawn = (port) async {
      final w = await Worker.spawnSender(
        host: host,
        port: port,
        tid: tid,
        key: key,
        files: locs,
        sizes: sizes,
        onMsg: (w, m) => onMsg(w, port, m),
      );
      if (over) {
        unawaited(w.stop());
      } else {
        workers.add(w);
      }
    };

    // Catches links that die silently, such as a phone changing networks.
    final watchdog = Timer.periodic(const Duration(seconds: 2), (_) {
      if (missing > 0 && lastAck.elapsed.inSeconds > 20) ch.destroy();
    });
    try {
      for (final p in ports.take(map.total < streams ? map.total : streams)) {
        unawaited(spawn(p));
      }
      while (true) {
        final m = await ch.next();
        if (!t.running) throw _Fatal(TState.cancelled, null);
        switch (m['t']) {
          case 'ack':
            final i = m['i'] as int;
            lastAck = Stopwatch()..start();
            for (final w in workers) {
              w.inflight.remove(i);
            }
            if (i >= 0 && i < map.total && !_bit(have, i)) {
              _setBit(have, i);
              missing--;
              t._add(map.locate(i).$3);
            }
          case 'done':
            return true;
          case 'cancel':
            throw _Fatal(TState.cancelled, 'Cancelled on the other device');
          case 'fail':
            throw _Fatal(TState.failed, 'Receiver: ${m['m']}');
        }
      }
    } on _Fatal {
      rethrow;
    } catch (_) {
      if (fatal != null) throw fatal!;
      if (!t.running) throw _Fatal(TState.cancelled, null);
      return false;
    } finally {
      over = true;
      watchdog.cancel();
      await Future.wait([for (final w in workers.toList()) w.stop()]);
    }
  }

  // ------------------------------------------------------------- receiving

  Future<void> _answerOffer(
    Channel ch,
    TrustedPeer peer,
    String from,
    Map<String, dynamic> m,
  ) async {
    final tid = base64Decode(m['tid']);
    final files = m['files'] as List;
    if (tid.length != 16 || files.isEmpty || files.length > 20000) {
      throw WireError('Bad offer');
    }
    final names = <String>[];
    final sizes = <int>[];
    for (final f in files) {
      names.add(safeName(f[0] as String));
      final s = f[1] as int;
      if (s < 0 || s > 1 << 43) throw WireError('Bad size'); // 8 TB
      sizes.add(s);
    }
    final total = sizes.fold(0, (a, b) => a + b);
    if (total > 1 << 43) throw WireError('Bad size');
    if (!peer.autoAccept) {
      final p = OfferPrompt(peer, names, total, ch.done);
      if (!await _ask(p, () => onOffer(p))) {
        ch.send({'t': 'reject'});
        return ch.close();
      }
    }
    final t = Transfer(true, peer.name, names, total).._active();
    final s = _Incoming(peer, tid, sizes, from, t)..ch = ch;
    transfers.insert(0, t);
    t._onCancel = () async {
      s.ch?.send({'t': 'cancel'});
      await _abort(s, TState.cancelled, null);
    };
    onChange();
    try {
      for (var i = 0; i < names.length; i++) {
        s.targets.add(await targets(names[i], sizes[i]));
        if (s.over) {
          await s.targets.last.abort();
          return;
        }
      }
      _incoming[hex(tid)] = s;
      s.idle = Timer.periodic(const Duration(seconds: 10), (_) {
        // Ticks, not wall time: a sleeping phone does not use up its allowance.
        if (++s.idleTicks > 60) {
          if (t.running) {
            unawaited(_abort(s, TState.failed, 'Connection lost'));
          } else {
            _drop(s);
          }
        }
      });
      await _listenData(s);
    } catch (e) {
      ch.send({'t': 'fail', 'm': 'could not create the file'});
      await _abort(s, TState.failed, _friendly(e));
      return;
    }
    if (s.over) return;
    ch.send({
      't': 'accept',
      'key': base64Encode(s.key),
      'ports': _ports[s],
      'have': base64Encode(s.have),
    });
    if (s.count == s.map.total) await _finish(s);
    await _watch(s, ch);
  }

  final _ports = Expando<List<int>>();

  Future<void> _listenData(_Incoming s) async {
    final ports = <int>[];
    final n = s.map.total < streams ? s.map.total : streams;
    final ready = Completer<void>();
    if (n == 0) ready.complete();
    final batch = <Worker>[];
    for (var k = 0; k < n; k++) {
      batch.add(
        await Worker.spawnReceiver(
          from: s.from,
          tid: s.tid,
          key: s.key,
          files: [for (final x in s.targets) (x.path, x.fd)],
          sizes: s.sizes,
          onMsg: (w, m) {
            if (m is WReady) {
              ports.add(m.port);
              if (ports.length == n && !ready.isCompleted) ready.complete();
            } else if (m is WAck) {
              _onChunk(s, m.chunk);
            } else if (m is WFail) {
              if (!ready.isCompleted) ready.completeError(WireError(m.message));
              s.ch?.send({'t': 'fail', 'm': m.message});
              unawaited(_abort(s, TState.failed, m.message));
            }
          },
        ),
      );
    }
    s.workers = batch;
    await ready.future.timeout(const Duration(seconds: 10));
    _ports[s] = ports;
  }

  void _onChunk(_Incoming s, int i) {
    if (s.over) return;
    s.idleTicks = 0;
    if (!_bit(s.have, i)) {
      _setBit(s.have, i);
      s.count++;
      s.t._add(s.map.locate(i).$3);
    }
    s.ch?.send({'t': 'ack', 'i': i});
    if (s.count == s.map.total) unawaited(_finish(s));
  }

  Future<void> _finish(_Incoming s) async {
    if (s.over) return;
    s.over = true;
    await _stopWorkers(s);
    try {
      for (final x in s.targets) {
        s.t.saved.add(await x.commit());
      }
      s.t._end(TState.done);
      s.ch?.send({'t': 'done'});
      // Kept for a while so a sender that lost the link can still learn that
      // everything arrived.
    } catch (e) {
      s.t._end(TState.failed, 'Could not save: ${_friendly(e)}');
      s.ch?.send({'t': 'fail', 'm': 'could not save the file'});
      for (final x in s.targets.skip(s.t.saved.length)) {
        await x.abort().catchError((_) {});
      }
      _drop(s);
    }
    onChange();
  }

  Future<void> _stopWorkers(_Incoming s) async {
    final w = s.workers;
    s.workers = [];
    await Future.wait([for (final x in w) x.stop()]);
  }

  void _drop(_Incoming s) {
    s.idle?.cancel();
    _incoming.remove(hex(s.tid));
  }

  Future<void> _abort(_Incoming s, TState state, String? why) async {
    if (s.over) return;
    s.over = true;
    s.t._end(state, why);
    _drop(s);
    await _stopWorkers(s);
    for (final x in s.targets) {
      await x.abort().catchError((_) {});
    }
    await s.ch?.close();
    onChange();
  }

  Future<void> _watch(_Incoming s, Channel ch) async {
    try {
      while (true) {
        final m = await ch.next();
        if (m['t'] == 'cancel') {
          await _abort(
            s,
            TState.cancelled,
            m['m'] as String? ?? 'Cancelled on the other device',
          );
          return;
        }
      }
    } catch (_) {
      if (identical(s.ch, ch) && s.t.state == TState.active) {
        s.t.state = TState.reconnecting;
        onChange();
      }
    }
  }

  Future<void> _answerResume(
    Channel ch,
    TrustedPeer peer,
    String from,
    Map<String, dynamic> m,
  ) async {
    final s = _incoming[hex(base64Decode(m['tid']))];
    if (s == null || s.peer.id != peer.id) {
      ch.send({'t': 'fail', 'm': 'The receiver no longer has this transfer'});
      return ch.close();
    }
    final old = s.ch;
    s.ch = ch;
    old?.destroy();
    if (!s.over) {
      s.from = from;
      await _stopWorkers(s);
      if (!s.over) await _listenData(s);
    }
    // The last chunk may have landed and the files are being published.
    while (s.over && s.t.running) {
      await Future.delayed(const Duration(milliseconds: 100));
    }
    if (s.over) {
      ch.send({'t': s.t.state == TState.done ? 'done' : 'fail'});
      return ch.close();
    }
    s.t._active();
    s.idleTicks = 0;
    onChange();
    ch.send({'t': 'accept', 'ports': _ports[s], 'have': base64Encode(s.have)});
    await _watch(s, ch);
  }
}

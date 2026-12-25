import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as c;
import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lanbeam/core/discovery.dart';
import 'package:lanbeam/core/node.dart';
import 'package:lanbeam/core/storage.dart';
import 'package:lanbeam/core/store.dart';
import 'package:lanbeam/core/util.dart';
import 'package:lanbeam/core/wire.dart';
import 'package:lanbeam/core/workers.dart';

late Directory tmp;
var _n = 0;

class Dev {
  late Node node;
  late Directory inbox;
  final codes = <String>[], texts = <String>[];
  bool yesPair = true, yesOffer = true;
  static Future<Dev> make(String name) async {
    final d = Dev();
    final dir = Directory('${tmp.path}/${_n++}-$name');
    d.inbox = Directory('${dir.path}/inbox');
    d.node = Node(
      store: await Store.open(Directory('${dir.path}/cfg'), name),
      targets: directoryTargets(() => d.inbox),
      onPair: (p) {
        d.codes.add(p.code);
        p.answer(d.yesPair);
      },
      onOffer: (p) => p.answer(d.yesOffer),
      onText: (_, t) => d.texts.add(t),
      onChange: () {},
      port: 0,
      udpPort: 0,
    );
    await d.node.start();
    addTearDown(d.node.stop);
    return d;
  }

  int leftovers() => inbox.existsSync()
      ? inbox.listSync().where((f) => f.path.endsWith('.part')).length
      : 0;
}

Future<(Dev, Dev, TrustedPeer)> pairOf() async {
  final a = await Dev.make('A'), b = await Dev.make('B');
  final p = await a.node.pair('127.0.0.1', b.node.boundPort);
  return (a, b, p);
}

File mk(String name, int size) {
  final f = File('${tmp.path}/src${_n++}/$name')..createSync(recursive: true);
  final r = Random(size), o = f.openSync(mode: FileMode.write);
  for (var left = size; left > 0;) {
    final n = min(left, 1 << 20);
    final b = Uint8List(n);
    final w = b.buffer.asUint32List(0, n ~/ 4);
    for (var i = 0; i < w.length; i++) {
      w[i] = r.nextInt(1 << 32);
    }
    for (var i = w.length * 4; i < n; i++) {
      b[i] = r.nextInt(256);
    }
    o.writeFromSync(b);
    left -= n;
  }
  o.closeSync();
  return f;
}

Future<String> sum(String p) async =>
    (await c.sha256.bind(File(p).openRead()).first).toString();

SourceFile src(File f, [String? name]) =>
    SourceFile(name ?? f.uri.pathSegments.last, f.lengthSync(), path: f.path);

void main() {
  setUpAll(() => tmp = Directory.systemTemp.createTempSync('lanbeam'));
  tearDownAll(() => tmp.deleteSync(recursive: true));

  test(
    'pairing shows the same code on both sides and stores one key',
    () async {
      final (a, b, p) = await pairOf();
      expect(a.codes.single, b.codes.single);
      expect(a.codes.single, matches(r'^\d{6}$'));
      expect(b.node.store.peers[a.node.store.id]!.key, p.key);
      // Survives a restart.
      final again = await Store.open(
        Directory('${b.inbox.parent.path}/cfg'),
        'x',
      );
      expect(again.id, b.node.store.id);
      expect(again.peers.keys, [a.node.store.id]);
    },
  );

  test('declining on either side pairs neither', () async {
    for (final who in [0, 1]) {
      final a = await Dev.make('A'), b = await Dev.make('B');
      [a, b][who].yesPair = false;
      await expectLater(
        a.node.pair('127.0.0.1', b.node.boundPort),
        throwsA(isA<WireError>()),
      );
      await Future.delayed(const Duration(milliseconds: 200));
      expect(a.node.store.peers, isEmpty);
      expect(b.node.store.peers, isEmpty);
    }
  });

  test('a man in the middle makes the two codes differ', () async {
    final a = await Dev.make('A'), b = await Dev.make('B');
    b.yesPair = false;
    a.yesPair = false;
    final evil = await Store.open(Directory('${tmp.path}/evil'), 'E');
    final sv = await SecureServerSocket.bind(
      '127.0.0.1',
      0,
      evil.serverContext(),
    );
    addTearDown(sv.close);
    sv.listen((s) async {
      try {
        // Relays every message, swapping in its own identity towards B.
        final fromA = Channel(s);
        final (toB, _) = await dial('127.0.0.1', b.node.boundPort);
        fromA.send(await toB.next());
        toB.send(await fromA.next());
        fromA.send(await toB.next());
        toB.send(await fromA.next());
      } catch (_) {}
    });
    await expectLater(a.node.pair('127.0.0.1', sv.port), throwsA(anything));
    await Future.delayed(const Duration(milliseconds: 200));
    expect(a.codes.length, 1);
    expect(b.codes.length, 1);
    expect(a.codes.single, isNot(b.codes.single));
  });

  test('strangers and impostors are refused', () async {
    final (a, b, _) = await pairOf();
    final x = await Dev.make('X');
    // X claims to be paired with B using a made-up key.
    final fake = TrustedPeer(b.node.store.id, 'B', 'linux', randomBytes(32))
      ..lastHost = '127.0.0.1'
      ..lastPort = b.node.boundPort;
    await expectLater(x.node.sendText(fake, 'hi'), throwsA(isA<WireError>()));
    // X steals A's id but has no key.
    final (ch, _) = await dial('127.0.0.1', b.node.boundPort);
    await ch.next();
    ch.send({'t': 'hello', 'id': a.node.store.id, 'proof': 'AAAA'});
    expect((await ch.next())['t'], 'err');
    // X answers at B's address: the pinned certificate must not match.
    await expectLater(
      dial('127.0.0.1', x.node.boundPort, pin: b.node.store.id),
      throwsA(isA<HandshakeException>()),
    );
    expect(b.texts, isEmpty);
  });

  test('files of every awkward size arrive intact', () async {
    final (a, b, p) = await pairOf();
    final files = [
      mk('empty', 0),
      mk('one', 1),
      mk('exact.bin', chunkSize),
      mk('exact+1.bin', chunkSize + 1),
      mk('فلم movie.mkv', 60 * 1000 * 1000 + 7),
      for (var i = 0; i < 150; i++) mk('p$i.jpg', 3000 + i),
    ];
    final (t, end) = a.node.sendFiles(p, [for (final f in files) src(f)]);
    await end;
    expect(t.state, TState.done, reason: t.error);
    final r = b.node.transfers.single;
    expect(r.state, TState.done);
    for (var i = 0; i < files.length; i++) {
      expect(await sum(r.saved[i]), await sum(files[i].path));
    }
    expect(b.leftovers(), 0);
    expect(a.node.transfers.single.bytes, t.total);
  });

  test('only empty files still completes', () async {
    final (a, b, p) = await pairOf();
    final (t, end) = a.node.sendFiles(p, [src(mk('e', 0))]);
    await end;
    expect(t.state, TState.done, reason: t.error);
    expect(File(b.node.transfers.single.saved.single).lengthSync(), 0);
  });

  test('works in the reverse direction, and sends text', () async {
    final (a, b, _) = await pairOf();
    final back = b.node.store.peers[a.node.store.id]!
      ..lastHost = '127.0.0.1'
      ..lastPort = a.node.boundPort;
    final f = mk('r.bin', 5000000);
    final (t, end) = b.node.sendFiles(back, [src(f)]);
    await end;
    expect(t.state, TState.done, reason: t.error);
    expect(await sum(a.node.transfers.single.saved.single), await sum(f.path));
    await b.node.sendText(back, 'سلام\nhttps://example.com');
    expect(a.texts, ['سلام\nhttps://example.com']);
  });

  test('hostile names stay in the folder and never overwrite', () async {
    final (a, b, p) = await pairOf();
    b.inbox.createSync(recursive: true);
    File('${b.inbox.path}/x.txt').writeAsStringSync('mine');
    final f = mk('s', 10);
    final (t, end) = a.node.sendFiles(p, [
      src(f, '../../../evil.sh'),
      src(f, r'..\..\evil.sh'),
      src(f, '/etc/passwd'),
      src(f, '.bashrc'),
      src(f, '..'),
      src(f, 'x.txt'),
      src(f, 'photo\u202egpj.exe'),
      src(f, '${'ش' * 400}.mp4'),
    ]);
    await end;
    expect(t.state, TState.done, reason: t.error);
    final got = b.node.transfers.single.saved;
    for (final s in got) {
      expect(File(s).parent.absolute.uri, b.inbox.absolute.uri);
      expect(File(s).uri.pathSegments.last.startsWith('.'), isFalse, reason: s);
    }
    expect(got.toSet().length, got.length);
    expect(got[5], endsWith('/x (1).txt'));
    expect(got.last, endsWith('.mp4'));
    expect(File('${b.inbox.path}/x.txt').readAsStringSync(), 'mine');
  });

  test('Windows device names and trailing dots are defused', () {
    expect(safeName('NUL'), '_NUL');
    expect(safeName('con.txt'), '_con.txt');
    expect(safeName('COM1.tar.gz'), '_COM1.tar.gz');
    expect(safeName('console.txt'), 'console.txt');
    expect(safeName('a.txt. . '), 'a.txt');
    expect(safeName('... '), '_');
    expect(safeName(r'C:\Windows\x.dll:evil'), 'x.dll_evil');
  });

  test('discovery survives replies to ports that have closed', () async {
    var port = 0;
    final free = await RawDatagramSocket.bind('127.0.0.1', 0);
    port = free.port;
    free.close();
    final d = Discovery(
      id: 'a' * 64,
      name: () => 'D',
      tcpPort: () => 1,
      onChange: () {},
      udpPort: port,
    );
    await d.start();
    addTearDown(d.stop);
    List<int> probe(String id) => utf8.encode(
      jsonEncode({'lb': 1, 'id': id, 'n': 'x', 'os': 'y', 'p': 5, 'r': false}),
    );
    final to = InternetAddress('127.0.0.1');
    for (var i = 0; i < 20; i++) {
      final s = await RawDatagramSocket.bind('127.0.0.1', 0);
      s.send(probe('b' * 64), to, port);
      s.close(); // the answer now bounces
      await Future.delayed(const Duration(milliseconds: 20));
    }
    await Future.delayed(const Duration(milliseconds: 600));
    final c = await RawDatagramSocket.bind('127.0.0.1', 0);
    addTearDown(c.close);
    final answer = Completer<void>();
    c.listen((e) {
      if (c.receive() != null && !answer.isCompleted) answer.complete();
    });
    c.send(probe('c' * 64), to, port);
    await answer.future.timeout(const Duration(seconds: 3));
    expect(d.seen.keys, contains('c' * 64));
  });

  test('declined offer writes nothing', () async {
    final (a, b, p) = await pairOf();
    b.yesOffer = false;
    final (t, end) = a.node.sendFiles(p, [src(mk('d', 100))]);
    await end;
    expect(t.state, TState.declined);
    expect(b.inbox.existsSync(), isFalse);
  });

  test('links cut repeatedly mid-transfer: resumes and stays intact', () async {
    final (a, b, p) = await pairOf();
    final f = mk('big.bin', 400 * 1000 * 1000);
    final (t, end) = a.node.sendFiles(p, [src(f)]);
    var cuts = 0;
    for (final at in [0.1, 0.4, 0.7]) {
      while (t.running && t.progress < at) {
        await Future.delayed(const Duration(milliseconds: 5));
      }
      if (t.running) {
        b.node.debugDropLinks();
        cuts++;
      }
    }
    await end;
    expect(cuts, 3);
    expect(t.state, TState.done, reason: t.error);
    expect(await sum(b.node.transfers.single.saved.single), await sum(f.path));
    expect(b.leftovers(), 0);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('cancel from either side stops both and cleans up', () async {
    for (final sender in [true, false]) {
      final (a, b, p) = await pairOf();
      final (t, end) = a.node.sendFiles(p, [src(mk('c', 300 * 1000 * 1000))]);
      while (t.progress < .05) {
        await Future.delayed(const Duration(milliseconds: 5));
      }
      await (sender ? t : b.node.transfers.single).cancel();
      await end;
      await Future.delayed(const Duration(milliseconds: 400));
      expect(t.state, TState.cancelled);
      expect(b.node.transfers.single.state, TState.cancelled);
      expect(b.inbox.listSync(), isEmpty);
    }
  });

  test('data stream hides content; a flipped bit is never written', () async {
    final tid = randomBytes(16), key = randomBytes(32);
    final f = File('${tmp.path}/secret')
      ..writeAsStringSync('TOP-SECRET-MARKER' * 1000);
    final sizes = [f.lengthSync()];
    // Capture what a sender puts on the network.
    final sv = await ServerSocket.bind('127.0.0.1', 0);
    final wire = BytesBuilder();
    sv.listen((s) => s.listen(wire.add, onError: (_) {}));
    var fed = false;
    final tx = await Worker.spawnSender(
      host: '127.0.0.1',
      port: sv.port,
      tid: tid,
      key: key,
      files: [(f.path, null)],
      sizes: sizes,
      onMsg: (w, m) {
        if (m is WNext) {
          w.give(fed ? null : 0);
          fed = true;
        }
      },
    );
    await Future.delayed(const Duration(seconds: 1));
    await tx.stop();
    await sv.close();
    final cap = wire.takeBytes();
    expect(cap.length, 32 + 8 + sizes[0] + tagLen);
    expect(String.fromCharCodes(cap).contains('SECRET'), isFalse);

    Future<int> replay(Uint8List bytes) async {
      final out = File('${tmp.path}/out${_n++}')..createSync();
      final port = Completer<int>();
      var acks = 0;
      final rx = await Worker.spawnReceiver(
        from: '127.0.0.1',
        tid: tid,
        key: key,
        files: [(out.path, null)],
        sizes: sizes,
        onMsg: (w, m) {
          if (m is WReady) port.complete(m.port);
          if (m is WAck) acks++;
        },
      );
      final s = await Socket.connect('127.0.0.1', await port.future);
      s.add(bytes);
      await s.flush();
      await Future.delayed(const Duration(milliseconds: 500));
      s.destroy();
      await rx.stop();
      expect(out.lengthSync(), acks == 0 ? 0 : sizes[0]);
      return acks;
    }

    expect(await replay(cap), 1);
    for (final at in [3, 20, 33, 38, 45, cap.length - 1]) {
      final bad = Uint8List.fromList(cap)..[at] ^= 1;
      expect(await replay(bad), 0, reason: 'bit flipped at byte $at');
    }
  });

  test('raw file descriptor I/O (the Android path)', () async {
    final lib = DynamicLibrary.process();
    final open = lib
        .lookupFunction<
          Int32 Function(Pointer<Utf8>, Int32, VarArgs<(Int32,)>),
          int Function(Pointer<Utf8>, int, int)
        >('open');
    int fdOf(String p, int flags) => open(p.toNativeUtf8(), flags, 0x1a4);
    final (a, b, p) = await pairOf();
    final f = mk('fd.bin', 9 * 1000 * 1000), out = '${tmp.path}/fd.out';
    final b2 = Node(
      store: b.node.store,
      targets: (n, s) async => TargetFile(
        fd: fdOf(out, 0x42), // O_RDWR | O_CREAT
        commit: () async => out,
        abort: () async {},
      ),
      onPair: (_) {},
      onOffer: (o) => o.answer(true),
      onText: (_, _) {},
      onChange: () {},
      port: 0,
      udpPort: 0,
    );
    await b2.start();
    addTearDown(b2.stop);
    p.lastPort = b2.boundPort;
    final (t, end) = a.node.sendFiles(p, [
      SourceFile('fd.bin', f.lengthSync(), fd: fdOf(f.path, 0)),
    ]);
    await end;
    expect(t.state, TState.done, reason: t.error);
    expect(await sum(out), await sum(f.path));
  }, skip: !Platform.isLinux); // pread64 exists on Linux and Android only
}

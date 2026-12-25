// Loopback throughput of the full encrypted path, disk included.
//   dart build cli -t tool/bench.dart  (or: dart run tool/bench.dart [MB])
import 'dart:io';

import 'package:lanbeam/core/node.dart';
import 'package:lanbeam/core/storage.dart';
import 'package:lanbeam/core/store.dart';

Future<Node> mk(String dir, {int port = 0}) async {
  final n = Node(
    store: await Store.open(Directory('$dir/cfg'), dir.split('/').last),
    targets: directoryTargets(() => Directory('$dir/in')),
    onPair: (p) => p.answer(true),
    onOffer: (p) => p.answer(true),
    onText: (_, _) {},
    onChange: () {},
    port: port,
    udpPort: 0,
  );
  await n.start();
  return n;
}

void main(List<String> a) async {
  final mb = a.isEmpty ? 1000 : int.parse(a[0]);
  final tmp = Directory.systemTemp.createTempSync('lbbench');
  final f = File('${tmp.path}/movie.bin');
  final o = f.openSync(mode: FileMode.write);
  final block = List.generate(1000000, (i) => (i * 31 + (i >> 8)) & 255);
  for (var i = 0; i < mb; i++) {
    o.writeFromSync(block);
  }
  o.closeSync();
  final x = await mk('${tmp.path}/a'), y = await mk('${tmp.path}/b');
  final p = await x.pair('127.0.0.1', y.boundPort);
  for (var i = 0; i < 3; i++) {
    final (t, end) = x.sendFiles(p, [
      SourceFile('movie.bin', f.lengthSync(), path: f.path),
    ]);
    await end;
    print('${t.state.name} ${(t.averageSpeed / 1e6).round()} MB/s');
  }
  tmp.deleteSync(recursive: true);
  exit(0);
}

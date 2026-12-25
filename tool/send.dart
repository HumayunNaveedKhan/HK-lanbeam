// Headless sender for testing: dart run tool/send.dart <config dir> <file>...
// Uses the first paired device in the config directory.
import 'dart:io';
import 'package:lanbeam/core/node.dart';
import 'package:lanbeam/core/storage.dart';
import 'package:lanbeam/core/store.dart';

void main(List<String> a) async {
  final n = Node(
    store: await Store.open(Directory(a[0]), 'cli'),
    targets: directoryTargets(() => Directory.current),
    onPair: (p) => p.answer(false),
    onOffer: (p) => p.answer(false),
    onText: (_, _) {},
    onChange: () {},
  );
  await n.start();
  final (t, end) = n.sendFiles(n.store.peers.values.first, [
    for (final f in a.skip(1))
      SourceFile(f.split('/').last, File(f).lengthSync(), path: f),
  ]);
  await end;
  stdout.writeln(
    '${t.state.name} ${t.error ?? ''} ${(t.averageSpeed / 1e6).toStringAsFixed(1)} MB/s',
  );
  exit(0);
}

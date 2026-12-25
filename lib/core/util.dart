import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as c;

final _rng = Random.secure();

Uint8List randomBytes(int n) =>
    Uint8List.fromList(List.generate(n, (_) => _rng.nextInt(256)));

Uint8List sha256(List<int> data) =>
    Uint8List.fromList(c.sha256.convert(data).bytes);

Uint8List hmac(List<int> key, List<List<int>> parts) {
  final b = BytesBuilder(copy: false);
  for (final p in parts) {
    // Length-prefix every part so two different splits never collide.
    b.add((ByteData(4)..setUint32(0, p.length)).buffer.asUint8List());
    b.add(p);
  }
  return Uint8List.fromList(c.Hmac(c.sha256, key).convert(b.takeBytes()).bytes);
}

bool constEq(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}

String hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

Uint8List unhex(String s) => Uint8List.fromList([
  for (var i = 0; i + 1 < s.length; i += 2)
    int.parse(s.substring(i, i + 2), radix: 16),
]);

/// Commitment to the initiator's nonce, sent before the responder's nonce is
/// known. It stops a man in the middle from searching for a matching code.
Uint8List pairCommit(String initiatorId, List<int> nonce) =>
    hmac(utf8.encode('lanbeam-commit-v1'), [unhex(initiatorId), nonce]);

/// The 6-digit code both users compare. It covers both certificate
/// fingerprints, so an interposed certificate changes the code.
String pairCode(String idA, String idB, List<int> nonceA, List<int> nonceB) {
  final h = hmac(utf8.encode('lanbeam-sas-v1'), [
    unhex(idA),
    unhex(idB),
    nonceA,
    nonceB,
  ]);
  var v = 0;
  for (var i = 0; i < 6; i++) {
    v = v * 256 + h[i];
  }
  return (v % 1000000).toString().padLeft(6, '0');
}

Uint8List authProof(
  List<int> pairKey,
  String fromId,
  String toId,
  List<int> nonce,
) => hmac(pairKey, [
  utf8.encode('lanbeam-auth-v1'),
  unhex(fromId),
  unhex(toId),
  nonce,
]);

/// Each data connection gets its own AES key, so the per-connection counter
/// can never repeat a (key, nonce) pair.
Uint8List dataConnKey(List<int> transferKey, List<int> tid, List<int> salt) =>
    hmac(transferKey, [utf8.encode('lanbeam-data-v1'), tid, salt]);

/// Turns a name received from the network into a safe single file name.
String safeName(String raw) {
  var s = raw.split(RegExp(r'[/\\]')).last;
  s = s
      .replaceAll(
        RegExp(r'[\x00-\x1f\x7f<>:"|?*\u202a-\u202e\u2066-\u2069]'),
        '_',
      )
      .trim();
  s = s.replaceFirst(RegExp(r'^\.+'), '_');
  // Windows drops trailing dots and spaces, and treats CON, NUL and similar
  // names as hardware devices whatever their extension.
  s = s.replaceFirst(RegExp(r'[. ]+$'), '');
  if (RegExp(
    r'^(con|prn|aux|nul|com[0-9]|lpt[0-9])(\.|$)',
    caseSensitive: false,
  ).hasMatch(s)) {
    s = '_$s';
  }
  // ext4 and APFS limit names to 255 bytes; leave room for " (n)" and ".part".
  if (utf8.encode(s).length > 200) {
    final dot = s.lastIndexOf('.');
    final ext = dot > 0 && s.length - dot <= 12 ? s.substring(dot) : '';
    var stem = ext.isEmpty ? s : s.substring(0, dot);
    while (utf8.encode(stem).length > 200 - utf8.encode(ext).length) {
      stem = String.fromCharCodes(stem.runes.toList()..removeLast());
    }
    s = '$stem$ext';
  }
  return s.isEmpty ? 'file' : s;
}

String fmtBytes(num b) {
  const u = ['B', 'KB', 'MB', 'GB', 'TB'];
  var i = 0;
  while (b >= 1000 && i < u.length - 1) {
    b /= 1000;
    i++;
  }
  return '${b.toStringAsFixed(i == 0 || b >= 100 ? 0 : 1)} ${u[i]}';
}

import 'dart:convert';
import 'dart:io';

import 'package:basic_utils/basic_utils.dart' show CryptoUtils, X509Utils;
import 'package:pointycastle/export.dart' show ECPrivateKey, ECPublicKey;

import 'util.dart';

class TrustedPeer {
  TrustedPeer(this.id, this.name, this.os, this.key, {this.autoAccept = false});
  final String id; // SHA-256 of the peer's TLS certificate
  String name;
  String os;
  final List<int> key; // 256-bit secret agreed during pairing
  bool autoAccept;
  String? lastHost;
  int? lastPort;

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'os': os,
    'key': base64Encode(key),
    'auto': autoAccept,
    'host': lastHost,
    'port': lastPort,
  };

  static TrustedPeer fromJson(Map<String, dynamic> j) =>
      TrustedPeer(
          j['id'],
          j['name'],
          j['os'],
          base64Decode(j['key']),
          autoAccept: j['auto'] == true,
        )
        ..lastHost = j['host']
        ..lastPort = j['port'];
}

/// Device identity and paired devices, kept in the app's private directory.
class Store {
  Store._(this._file);
  final File _file;
  late String certPem, keyPem, id, name;
  final Map<String, TrustedPeer> peers = {};

  static Future<Store> open(Directory dir, String defaultName) async {
    await dir.create(recursive: true);
    final s = Store._(File('${dir.path}/lanbeam.json'));
    if (await s._file.exists()) {
      final j = jsonDecode(await s._file.readAsString());
      s.certPem = j['cert'];
      s.keyPem = j['priv'];
      s.name = j['name'];
      for (final p in j['peers']) {
        final t = TrustedPeer.fromJson(p);
        s.peers[t.id] = t;
      }
    } else {
      final pair = CryptoUtils.generateEcKeyPair();
      final priv = pair.privateKey as ECPrivateKey;
      final csr = X509Utils.generateEccCsrPem(
        {'CN': 'lanbeam'},
        priv,
        pair.publicKey as ECPublicKey,
      );
      s.certPem = X509Utils.generateSelfSignedCertificate(priv, csr, 7300);
      s.keyPem = CryptoUtils.encodeEcPrivateKeyToPem(priv);
      s.name = defaultName;
      await s.save();
    }
    s.id = hex(sha256(CryptoUtils.getBytesFromPEMString(s.certPem)));
    return s;
  }

  Future<void> _pending = Future.value();

  Future<void> save() {
    final text = jsonEncode({
      'cert': certPem,
      'priv': keyPem,
      'name': name,
      'peers': [for (final p in peers.values) p.toJson()],
    });
    // Serialised, and written to a temp file then renamed, so a power cut
    // cannot leave a half-written identity.
    return _pending = _pending.catchError((_) {}).then((_) async {
      final tmp = File('${_file.path}.tmp');
      await tmp.writeAsString('', flush: true);
      if (Platform.isMacOS || Platform.isLinux) {
        await Process.run('chmod', ['600', tmp.path]);
      }
      await tmp.writeAsString(text, flush: true);
      await tmp.rename(_file.path);
    });
  }

  SecurityContext serverContext() => SecurityContext(withTrustedRoots: false)
    ..useCertificateChainBytes(utf8.encode(certPem))
    ..usePrivateKeyBytes(utf8.encode(keyPem))
    ..minimumTlsProtocolVersion = TlsProtocolVersion.tls1_3;
}

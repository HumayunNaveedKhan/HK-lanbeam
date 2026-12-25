import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'util.dart';

/// A file to send: a path, or on Android an open file descriptor from the
/// system picker (so a 10 GB movie is never copied before sending).
class SourceFile {
  SourceFile(this.name, this.size, {this.path, this.fd})
    : assert(path != null || fd != null);
  final String name;
  final int size;
  final String? path;
  final int? fd;
}

/// A file being received.
class TargetFile {
  TargetFile({this.path, this.fd, required this.commit, required this.abort});
  final String? path;
  final int? fd;

  /// Publishes the finished file; returns where it ended up.
  final Future<String> Function() commit;
  final Future<void> Function() abort;
}

typedef TargetFactory = Future<TargetFile> Function(String name, int size);

/// Receives into a normal directory (macOS, iOS, Linux).
TargetFactory directoryTargets(Directory Function() dir) => (name, size) async {
  final d = dir();
  await d.create(recursive: true);
  final part = File('${d.path}/.lanbeam-${hex(randomBytes(8))}.part');
  await part.create(exclusive: true);
  return TargetFile(
    path: part.path,
    commit: () async {
      final dot = name.lastIndexOf('.');
      final stem = dot > 0 ? name.substring(0, dot) : name;
      final ext = dot > 0 ? name.substring(dot) : '';
      for (var i = 0; ; i++) {
        final f = File('${d.path}/${i == 0 ? name : '$stem ($i)$ext'}');
        // Never overwrite: reserve the name first, then rename over our own
        // empty placeholder.
        try {
          await f.create(exclusive: true);
        } on FileSystemException {
          if (await FileSystemEntity.type(f.path) !=
              FileSystemEntityType.notFound) {
            continue;
          }
          rethrow;
        }
        await part.rename(f.path);
        return f.path;
      }
    },
    abort: () async {
      if (await part.exists()) await part.delete();
    },
  );
};

/// Positioned reads and writes, either through dart:io or libc on a raw fd.
abstract class RandomIO {
  void readAt(Uint8List buf, int offset);
  void writeAt(Uint8List data, int offset);
  void close();

  static RandomIO open({String? path, int? fd, required bool write}) =>
      fd != null ? _FdIO(fd) : _PathIO(path!, write);
}

class _PathIO implements RandomIO {
  // append mode opens without truncating; every write seeks first.
  _PathIO(String path, bool write)
    : _f = File(path).openSync(mode: write ? FileMode.append : FileMode.read);
  final RandomAccessFile _f;

  @override
  void readAt(Uint8List buf, int offset) {
    _f.setPositionSync(offset);
    for (var n = 0; n < buf.length;) {
      final r = _f.readIntoSync(buf, n);
      if (r <= 0) throw const FileSystemException('File changed while sending');
      n += r;
    }
  }

  @override
  void writeAt(Uint8List data, int offset) {
    _f
      ..setPositionSync(offset)
      ..writeFromSync(data);
  }

  @override
  void close() => _f.closeSync();
}

typedef _IoN = IntPtr Function(Int32, Pointer<Uint8>, Size, Int64);
typedef _IoD = int Function(int, Pointer<Uint8>, int, int);

class _FdIO implements RandomIO {
  _FdIO(this._fd);
  final int _fd;
  Pointer<Uint8> _p = nullptr;
  int _cap = 0;

  // The 64-bit variants, so files over 2 GB work on 32-bit phones too.
  static final _lib = DynamicLibrary.process();
  static final _pread = _lib.lookupFunction<_IoN, _IoD>('pread64');
  static final _pwrite = _lib.lookupFunction<_IoN, _IoD>('pwrite64');

  void _ensure(int n) {
    if (n <= _cap) return;
    if (_p != nullptr) malloc.free(_p);
    _p = malloc<Uint8>(n);
    _cap = n;
  }

  void _all(_IoD op, int len, int offset, String what) {
    var retries = 0;
    for (var n = 0; n < len;) {
      final r = op(_fd, _p + n, len - n, offset + n);
      if (r > 0) {
        n += r;
        retries = 0;
      } else if (r == 0 || ++retries > 20) {
        // errno is not reliable across an FFI return, so EINTR is handled by a
        // bounded retry rather than by inspecting it.
        throw FileSystemException(what);
      }
    }
  }

  @override
  void readAt(Uint8List buf, int offset) {
    _ensure(buf.length);
    _all(_pread, buf.length, offset, 'Could not read the file');
    buf.setAll(0, _p.asTypedList(buf.length));
  }

  @override
  void writeAt(Uint8List data, int offset) {
    _ensure(data.length);
    _p.asTypedList(data.length).setAll(0, data);
    _all(_pwrite, data.length, offset, 'Could not write (storage full?)');
  }

  @override
  void close() {
    if (_p != nullptr) malloc.free(_p);
    _p = nullptr;
    _cap = 0;
  }
}

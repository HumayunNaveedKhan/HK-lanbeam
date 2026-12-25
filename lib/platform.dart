import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'core/storage.dart';

/// Everything that differs between Android, iOS and macOS.
class Native {
  static const _ch = MethodChannel('lanbeam/native');

  /// Linux only: lets two copies run side by side for testing.
  static final _home = Platform.isLinux
      ? Platform.environment['LANBEAM_HOME']
      : null;

  static Future<Directory> configDir() async => _home != null
      ? Directory('$_home/cfg')
      : await getApplicationSupportDirectory();

  static Future<String> deviceName() async {
    if (Platform.isAndroid) {
      return await _ch.invokeMethod<String>('deviceName') ?? 'Android phone';
    }
    if (Platform.isIOS) return 'iPhone';
    final h = Platform.localHostname.split('.').first;
    return h.isEmpty ? 'Computer' : h;
  }

  static Future<TargetFactory> targets() async {
    if (Platform.isAndroid) return _mediaStore;
    final dir = _home != null
        ? Directory('$_home/in')
        : Platform.isIOS
        ? await getApplicationDocumentsDirectory()
        : Directory(
            '${(await getDownloadsDirectory() ?? await getApplicationDocumentsDirectory()).path}/LANBeam',
          );
    return directoryTargets(() => dir);
  }

  static String get inboxLabel => Platform.isAndroid
      ? 'Download/LANBeam'
      : Platform.isIOS
      ? 'Files app > On My iPhone > HK-LanBeam'
      : Platform.isWindows
      ? r'Downloads\LANBeam'
      : 'Downloads/LANBeam';

  /// Android: writes straight into Download/LANBeam through a descriptor, so
  /// nothing is copied afterwards.
  static Future<TargetFile> _mediaStore(String name, int size) async {
    final r = (await _ch.invokeMapMethod<String, dynamic>('create', {
      'name': name,
    }))!;
    final args = {'uri': r['uri'], 'fd': r['fd']};
    return TargetFile(
      fd: r['fd'] as int,
      commit: () async {
        await _ch.invokeMethod('commit', args);
        return r['uri'] as String;
      },
      abort: () => _ch.invokeMethod('abort', args),
    );
  }

  static Future<List<SourceFile>> pick({required bool media}) async {
    if (Platform.isAndroid) {
      final l = await _ch.invokeListMethod<Map>('pick', {'media': media}) ?? [];
      return [
        for (final m in l)
          SourceFile(m['name'], m['size'] as int, fd: m['fd'] as int),
      ];
    }
    final l = await FilePicker.pickFiles(
      type: media && Platform.isIOS ? FileType.media : FileType.any,
      // Originals: no HEVC to H.264 transcode, no recompression.
      darwinOptions: const DarwinOptions(
        assetRepresentationMode: DarwinAssetRepresentationMode.current,
        orderedSelection: false,
      ),
    );
    return fromPaths([for (final f in l) ?f.path]);
  }

  static Future<List<SourceFile>> fromPaths(List<String> paths) async => [
    for (final p in paths)
      if (await FileSystemEntity.isFile(p))
        SourceFile(
          File(p).uri.pathSegments.last,
          await File(p).length(),
          path: p,
        ),
  ];

  /// Frees picker resources once every send that used them has ended.
  static Future<void> release(List<SourceFile> files) async {
    if (Platform.isAndroid) {
      await _ch.invokeMethod('closeFds', [for (final f in files) ?f.fd]);
    } else if (Platform.isIOS) {
      await FilePicker.clearTemporaryFiles(); // the picker's private copies
    }
  }

  static Future<void> wifiLock(bool on) async {
    if (Platform.isAndroid) await _ch.invokeMethod('wifiLock', on);
  }

  static Future<void> open(String saved) async {
    if (Platform.isAndroid) {
      await _ch.invokeMethod('open', saved);
    } else if (Platform.isMacOS) {
      await Process.run('/usr/bin/open', ['-R', saved]);
    } else if (Platform.isWindows) {
      await Process.run('explorer.exe', [
        '/select,',
        saved.replaceAll('/', r'\'),
      ]);
    }
  }
}

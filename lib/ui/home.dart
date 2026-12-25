import 'dart:async';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../core/discovery.dart';
import '../core/node.dart';
import '../core/storage.dart';
import '../core/store.dart';
import '../core/util.dart';
import '../platform.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  Node? node;
  String? startError;
  final selected = <String>{};
  List<String> addresses = [];
  Timer? _ticker;
  bool _awake = false, _dropping = false, _picking = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _boot();
  }

  Future<void> _boot() async {
    try {
      final store = await Store.open(
        await Native.configDir(),
        await Native.deviceName(),
      );
      final n = Node(
        store: store,
        targets: await Native.targets(),
        onPair: _onPair,
        onOffer: _onOffer,
        onText: _onText,
        onChange: _changed,
      );
      await n.start();
      node = n;
      await _readAddresses();
    } catch (e) {
      startError = '$e';
    }
    if (mounted) setState(() {});
  }

  Future<void> _readAddresses() async {
    addresses = [for (final a in await lanAddresses()) a.address];
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _ticker?.cancel();
    node?.stop();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s != AppLifecycleState.resumed) return;
    // iOS closes the sockets of suspended apps, so listen again on return.
    if (Platform.isIOS) {
      node?.start();
    } else {
      node?.discovery.sweep();
    }
    _readAddresses();
  }

  void _changed() {
    if (!mounted) return;
    final busy = node?.transfers.any((t) => t.running) ?? false;
    if (busy != _awake) {
      _awake = busy;
      WakelockPlus.toggle(enable: busy).catchError((_) {});
      Native.wifiLock(busy).catchError((_) {});
      _ticker?.cancel();
      _ticker = busy
          ? Timer.periodic(
              const Duration(milliseconds: 250),
              (_) => setState(() {}),
            )
          : null;
    }
    setState(() {});
  }

  void _toast(String s) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(s)));

  // ------------------------------------------------------------- questions

  Future<void> _question(Prompt p, Widget Function(BuildContext) build) async {
    var open = true;
    final nav = Navigator.of(context);
    final route = DialogRoute<bool>(
      context: context,
      barrierDismissible: false,
      builder: build,
    );
    unawaited(
      p.closed.then((_) {
        if (open && mounted) nav.removeRoute(route);
      }),
    );
    final yes = await nav.push(route);
    open = false;
    p.answer(yes == true);
  }

  void _onPair(PairPrompt p) => _question(
    p,
    (c) => AlertDialog(
      title: Text('Pair with ${p.name}?'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text('Accept only if both screens show this same code.'),
          const SizedBox(height: 20),
          Text(
            '${p.code.substring(0, 3)} ${p.code.substring(3)}',
            style: Theme.of(c).textTheme.displayMedium
                ?.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
          ),
        ],
      ),
      actions: _yesNo(c, 'Codes differ', 'Codes match'),
    ),
  );

  void _onOffer(OfferPrompt p) => _question(
    p,
    (c) => AlertDialog(
      title: Text('${p.peer.name} wants to send'),
      content: Text(
        '${_files(p.names)}, ${fmtBytes(p.total)}\n'
        'Saves to ${Native.inboxLabel}',
      ),
      actions: _yesNo(c, 'Decline', 'Accept'),
    ),
  );

  List<Widget> _yesNo(BuildContext c, String no, String yes) => [
    TextButton(onPressed: () => Navigator.pop(c, false), child: Text(no)),
    FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(yes)),
  ];

  void _onText(TrustedPeer from, String text) => showDialog<void>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text('Text from ${from.name}'),
      content: SingleChildScrollView(child: SelectableText(text)),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(c),
          child: const Text('Close'),
        ),
        FilledButton(
          onPressed: () {
            Clipboard.setData(ClipboardData(text: text));
            Navigator.pop(c);
            _toast('Copied');
          },
          child: const Text('Copy'),
        ),
      ],
    ),
  );

  static String _files(List<String> n) =>
      n.length == 1 ? n.first : '${n.length} files';

  // --------------------------------------------------------------- actions

  Future<void> _pair(String host, int port) async {
    try {
      final p = await node!.pair(host, port);
      selected.add(p.id);
      if (mounted) _toast('Paired with ${p.name}');
    } catch (e) {
      if (mounted) {
        _toast(e is SocketException ? 'Could not reach $host' : '$e');
      }
    }
    _changed();
  }

  List<TrustedPeer> get _targets => [
    for (final p in node!.store.peers.values)
      if (selected.contains(p.id)) p,
  ];

  Future<void> _pick({required bool media}) async {
    if (_picking) return;
    setState(() => _picking = true);
    try {
      final f = await Native.pick(media: media);
      if (f.isNotEmpty) await _send(f);
    } catch (e) {
      if (mounted) _toast('Could not open the files: $e');
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  Future<void> _send(List<SourceFile> files) async {
    final ends = [for (final p in _targets) node!.sendFiles(p, files).$2];
    // Picker copies are shared, so free them only when nothing is sending.
    unawaited(
      Future.wait(ends)
          .then((_) async {
            if (Platform.isIOS &&
                node!.transfers.any((t) => t.running && !t.incoming)) {
              return;
            }
            await Native.release(files);
          })
          .catchError((_) {}),
    );
  }

  Future<void> _text() async {
    final c = TextEditingController();
    final t = await showDialog<String>(
      context: context,
      builder: (x) => AlertDialog(
        title: const Text('Send text'),
        content: SizedBox(
          width: 420,
          child: TextField(
            controller: c,
            autofocus: true,
            minLines: 4,
            maxLines: 10,
            decoration: const InputDecoration(hintText: 'Text or link'),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(x),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(x, c.text),
            child: const Text('Send text'),
          ),
        ],
      ),
    );
    if (t == null || t.isEmpty) return;
    for (final p in _targets) {
      try {
        await node!.sendText(p, t);
        if (mounted) _toast('Text sent to ${p.name}');
      } catch (e) {
        if (mounted) {
          _toast('${p.name}: ${e is SocketException ? 'not reachable' : e}');
        }
      }
    }
  }

  Future<String?> _input(String title, String hint, String ok, String init) {
    final c = TextEditingController(text: init);
    return showDialog<String>(
      context: context,
      builder: (x) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: c,
          autofocus: true,
          decoration: InputDecoration(hintText: hint),
          onSubmitted: (v) => Navigator.pop(x, v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(x),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(x, c.text.trim()),
            child: Text(ok),
          ),
        ],
      ),
    );
  }

  Future<void> _byAddress() async {
    final v = await _input('Pair by address', '192.168.1.20', 'Pair', '');
    if (v == null || v.isEmpty) return;
    final parts = v.split(':');
    if (InternetAddress.tryParse(parts[0]) == null) {
      _toast('Enter an address like 192.168.1.20');
      return;
    }
    await _pair(
      parts[0],
      parts.length > 1 ? int.tryParse(parts[1]) ?? lanbeamPort : lanbeamPort,
    );
  }

  Future<void> _rename() async {
    final v = await _input(
      'Name of this device',
      'My phone',
      'Save name',
      node!.store.name,
    );
    if (v == null || v.isEmpty) return;
    node!.store.name = clipName(v);
    await node!.store.save();
    _changed();
  }

  // ---------------------------------------------------------------- layout

  @override
  Widget build(BuildContext context) {
    final n = node;
    final scheme = Theme.of(context).colorScheme;
    Widget body;
    if (n == null) {
      body = Center(
        child: startError == null
            ? const CircularProgressIndicator()
            : Padding(
                padding: const EdgeInsets.all(24),
                child: Text('HK-LanBeam could not start: $startError'),
              ),
      );
    } else {
      body = ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          _heading(
            'Devices',
            trailing: TextButton(
              onPressed: _byAddress,
              child: const Text('Pair by address'),
            ),
          ),
          ..._devices(n, scheme),
          if (n.transfers.isNotEmpty) ...[
            const SizedBox(height: 16),
            _heading('Transfers'),
            for (final t in n.transfers) _transfer(t, scheme),
          ],
        ],
      );
      if (Platform.isMacOS || Platform.isLinux || Platform.isWindows) {
        body = DropTarget(
          onDragEntered: (_) => setState(() => _dropping = true),
          onDragExited: (_) => setState(() => _dropping = false),
          onDragDone: (d) async {
            setState(() => _dropping = false);
            if (_targets.isEmpty) return _toast('Select a device first');
            final f = await Native.fromPaths([for (final x in d.files) x.path]);
            if (f.isEmpty) return _toast('Folders are not supported yet');
            await _send(f);
          },
          child: Container(
            foregroundDecoration: _dropping
                ? BoxDecoration(
                    border: Border.all(color: scheme.primary, width: 3),
                  )
                : null,
            child: body,
          ),
        );
      }
    }
    return Scaffold(
      appBar: AppBar(
        title: n == null
            ? const Text('HK-LanBeam')
            : InkWell(
                onTap: _rename,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(n.store.name, overflow: TextOverflow.ellipsis),
                    Text(
                      addresses.isEmpty
                          ? 'Not on a local network'
                          : '${addresses.join(', ')}'
                                '${n.boundPort == lanbeamPort ? '' : ':${n.boundPort}'}',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
        actions: [
          IconButton(
            tooltip: 'Search again',
            icon: const Icon(Icons.refresh),
            onPressed: () {
              n?.discovery.sweep();
              _readAddresses();
            },
          ),
          IconButton(
            tooltip: 'About and licences',
            icon: const Icon(Icons.info_outline),
            onPressed: () => showAboutDialog(
              context: context,
              applicationName: 'HK-LanBeam',
              applicationVersion: '1.0.0',
              applicationLegalese:
                  'Copyright © 2026-27 HS Solutions. All rights reserved.',
            ),
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: body,
          ),
        ),
      ),
      bottomNavigationBar: n == null ? null : _sendBar(scheme),
    );
  }

  Widget _heading(String s, {Widget? trailing}) => SizedBox(
    height: 48,
    child: Row(
      children: [
        Expanded(
          child: Text(s, style: Theme.of(context).textTheme.titleMedium),
        ),
        ?trailing,
      ],
    ),
  );

  static IconData _icon(String os) => switch (os) {
    'android' => Icons.phone_android,
    'ios' => Icons.phone_iphone,
    'macos' => Icons.laptop_mac,
    'windows' => Icons.laptop_windows,
    _ => Icons.computer,
  };

  List<Widget> _devices(Node n, ColorScheme scheme) {
    final seen = n.discovery.seen;
    final fresh = [
      for (final p in seen.values)
        if (!n.store.peers.containsKey(p.id)) p,
    ];
    if (n.store.peers.isEmpty && fresh.isEmpty) {
      return [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 24),
          child: Text(
            'Looking for devices. Open HK-LanBeam on the other device and join '
            'the same Wi-Fi.'
            '${Platform.isIOS ? ' If iPhone asked about the local network, choose Allow.' : ''}',
          ),
        ),
      ];
    }
    return [
      for (final p in n.store.peers.values)
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          value: selected.contains(p.id),
          onChanged: (v) =>
              setState(() => v! ? selected.add(p.id) : selected.remove(p.id)),
          title: Text(p.name, overflow: TextOverflow.ellipsis),
          subtitle: Text(
            '${seen.containsKey(p.id) ? 'Online' : 'Not found'}'
            '${p.autoAccept ? ', accepts without asking' : ''}',
          ),
          secondary: Icon(
            _icon(p.os),
            color: seen.containsKey(p.id) ? scheme.primary : scheme.outline,
          ),
          controlAffinity: ListTileControlAffinity.leading,
        ).withMenu(
          PopupMenuButton<int>(
            tooltip: 'Options for ${p.name}',
            itemBuilder: (_) => [
              CheckedPopupMenuItem(
                value: 0,
                checked: p.autoAccept,
                child: const Text('Accept files without asking'),
              ),
              const PopupMenuItem(value: 1, child: Text('Unpair')),
            ],
            onSelected: (v) async {
              if (v == 0) {
                p.autoAccept = !p.autoAccept;
                await n.store.save();
              } else {
                selected.remove(p.id);
                await n.forget(p.id);
              }
              _changed();
            },
          ),
        ),
      for (final p in fresh)
        ListTile(
          contentPadding: const EdgeInsets.only(left: 12),
          leading: Icon(_icon(p.os)),
          title: Text(p.name, overflow: TextOverflow.ellipsis),
          subtitle: Text(p.host),
          trailing: FilledButton.tonal(
            onPressed: () => _pair(p.host, p.port),
            child: const Text('Pair'),
          ),
        ),
    ];
  }

  Widget _transfer(Transfer t, ColorScheme scheme) {
    final dir = t.incoming ? 'from' : 'to';
    final amount = '${fmtBytes(t.bytes)} of ${fmtBytes(t.total)}';
    final speed = t.speed;
    final left = speed > 0 ? ((t.total - t.bytes) / speed).ceil() : 0;
    final status = switch (t.state) {
      TState.waiting => 'Waiting for ${t.peerName} to accept',
      TState.active =>
        '$amount, ${fmtBytes(speed)}/s'
            '${left > 0 ? ', ${left >= 60 ? '${left ~/ 60} min ' : ''}${left % 60} s left' : ''}',
      TState.reconnecting => '$amount, reconnecting',
      TState.done =>
        '${fmtBytes(t.total)} at ${fmtBytes(t.averageSpeed)}/s'
            '${t.incoming ? '\nSaved to ${Native.inboxLabel}' : ''}',
      TState.declined => '${t.peerName} declined',
      TState.cancelled => t.error ?? 'Cancelled',
      TState.failed => 'Failed: ${t.error ?? 'unknown error'}',
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2, right: 12),
            child: Icon(
              t.incoming ? Icons.south_west : Icons.north_east,
              color: t.state == TState.failed ? scheme.error : scheme.primary,
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${_files(t.names)} $dir ${t.peerName}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                if (t.running)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: LinearProgressIndicator(
                      value: t.state == TState.waiting ? null : t.progress,
                    ),
                  ),
                Text(
                  status,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: t.state == TState.failed ? scheme.error : null,
                  ),
                ),
              ],
            ),
          ),
          if (t.running)
            IconButton(
              tooltip: 'Cancel',
              icon: const Icon(Icons.close),
              onPressed: t.cancel,
            )
          else if (t.incoming && t.state == TState.done)
            _savedAction(t),
        ],
      ),
    );
  }

  static final _img = RegExp(
    r'\.(jpe?g|png|heic|heif|gif|webp)$',
    caseSensitive: false,
  );
  static final _vid = RegExp(r'\.(mp4|mov|m4v)$', caseSensitive: false);

  Widget _savedAction(Transfer t) {
    if (Platform.isIOS) {
      final media = [
        for (final s in t.saved)
          if (_img.hasMatch(s) || _vid.hasMatch(s)) s,
      ];
      if (media.isEmpty) return const SizedBox();
      return TextButton(
        onPressed: () async {
          var ok = 0;
          for (final s in media) {
            try {
              await (_vid.hasMatch(s) ? Gal.putVideo(s) : Gal.putImage(s));
              ok++;
            } catch (_) {}
          }
          if (mounted) _toast('Added $ok of ${media.length} to Photos');
        },
        child: const Text('Add to Photos'),
      );
    }
    if (Platform.isLinux || (Platform.isAndroid && t.saved.length != 1)) {
      return const SizedBox();
    }
    return TextButton(
      onPressed: () =>
          Native.open(t.saved.first)
              .catchError((_) => _toast('No app can open this file')),
      child: Text(
        Platform.isMacOS
            ? 'Show in Finder'
            : Platform.isWindows
            ? 'Show in folder'
            : 'Open',
      ),
    );
  }

  Widget _sendBar(ColorScheme scheme) {
    final on = _targets.isNotEmpty && !_picking;
    return Material(
      color: scheme.surfaceContainer,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_picking)
                const Padding(
                  padding: EdgeInsets.only(bottom: 8),
                  child: Text('Preparing files'),
                )
              else if (node!.store.peers.isNotEmpty && _targets.isEmpty)
                const Padding(
                  padding: EdgeInsets.only(bottom: 8),
                  child: Text('Select a device to send to'),
                )
              else if (_awake && (Platform.isIOS || Platform.isAndroid))
                const Padding(
                  padding: EdgeInsets.only(bottom: 8),
                  child: Text('Keep HK-LanBeam open until the transfer ends'),
                ),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  FilledButton.icon(
                    onPressed: on ? () => _pick(media: false) : null,
                    icon: const Icon(Icons.insert_drive_file_outlined),
                    label: const Text('Files'),
                  ),
                  if (Platform.isIOS || Platform.isAndroid)
                    FilledButton.icon(
                      onPressed: on ? () => _pick(media: true) : null,
                      icon: const Icon(Icons.photo_library_outlined),
                      label: const Text('Photos'),
                    ),
                  FilledButton.tonalIcon(
                    onPressed: on ? _text : null,
                    icon: const Icon(Icons.notes),
                    label: const Text('Text'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

extension on Widget {
  Widget withMenu(Widget menu) => Row(
    children: [
      Expanded(child: this),
      menu,
    ],
  );
}

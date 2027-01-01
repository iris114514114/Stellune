import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../net/hosts.dart';
import '../../net/screen_video.dart';
import '../prism/prism.dart';

class DesktopVideo extends StatefulWidget {
  const DesktopVideo({
    super.key,
    required this.host,
    required this.deviceId,
    required this.placeholder,
    this.expanded = false,
    this.onExpand,
  });

  final PairedHost host;
  final Uint8List deviceId;
  final Widget placeholder;
  final bool expanded;
  final VoidCallback? onExpand;

  @override
  State<DesktopVideo> createState() => _DesktopVideoState();
}

class _DesktopVideoState extends State<DesktopVideo>
    with WidgetsBindingObserver {
  ScreenVideo? _video;
  bool _showing = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (ModalRoute.isCurrentOf(context) == false) _stop();
  }

  @override
  void didUpdateWidget(DesktopVideo old) {
    super.didUpdateWidget(old);
    final host = widget.host;
    if (host.id != old.host.id ||
        host.address != old.host.address ||
        host.port != old.host.port ||
        host.useBle != old.host.useBle ||
        !listEquals(host.key, old.host.key)) {
      _stop();
    }
    if (widget.expanded && !old.expanded && _video == null && _canPlay) {
      _video = ScreenVideo(widget.host, widget.deviceId);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && _video != null) setState(_stop);
  }

  void _stop() {
    _video?.close();
    _video = null;
    _showing = false;
  }

  void _toggle() {
    if (_video != null) {
      if (!widget.expanded) setState(_stop);
    } else if (!_canPlay) {
      _notice('Connect over Wi-Fi or Tailscale to view the desktop.');
    } else {
      setState(() => _video = ScreenVideo(widget.host, widget.deviceId));
    }
  }

  bool get _canPlay =>
      !widget.host.useBle && widget.host.address.trim().isNotEmpty;

  void _expand() {
    if (!_canPlay) {
      _notice('Connect over Wi-Fi or Tailscale to view the desktop.');
      return;
    }
    widget.onExpand?.call();
  }

  Future<void> _play(ScreenVideo video, int viewId) async {
    if (video != _video) return;
    final player = MethodChannel('app.airwand/desktop-video/$viewId');
    final startup = Stopwatch()..start();
    try {
      await video.play((frame) async {
        final ready = await player
            .invokeMethod<bool>('frame', frame)
            .timeout(const Duration(seconds: 3));
        if (ready == true && mounted && video == _video && !_showing) {
          setState(() => _showing = true);
        }
        if (!_showing && video == _video && startup.elapsed.inSeconds >= 5) {
          throw TimeoutException('Waiting for a decodable video frame');
        }
      });
    } catch (_) {
      if (mounted && video == _video) {
        setState(_stop);
        _notice(
            'Desktop video unavailable. Check that Stellune is up to date on Windows.');
      }
    }
  }

  void _notice(String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (kIsWeb ||
        defaultTargetPlatform != TargetPlatform.iOS ||
        widget.host.isMac) {
      return widget.placeholder;
    }
    if (widget.host.useBle) {
      return Stack(
        fit: StackFit.expand,
        children: [
          widget.placeholder,
          const Align(
            alignment: Alignment.bottomCenter,
            child: Padding(
              padding: EdgeInsets.fromLTRB(4, 0, 4, 6),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: _VideoRequiresWiFi(),
              ),
            ),
          ),
        ],
      );
    }
    final video = _video;
    return Semantics(
      button: video == null || !widget.expanded,
      label: video == null
          ? 'Play desktop video'
          : widget.expanded
              ? 'Desktop video'
              : 'Stop desktop video',
      hint: widget.onExpand != null ? 'Touch and hold to enlarge' : null,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: video == null || !widget.expanded ? _toggle : null,
        onLongPress: widget.onExpand == null ? null : _expand,
        child: video == null
            ? widget.placeholder
            : Stack(
                fit: StackFit.expand,
                children: [
                  IgnorePointer(
                    child: UiKitView(
                      key: ObjectKey(video),
                      viewType: 'app.airwand/desktop-video',
                      onPlatformViewCreated: (id) =>
                          unawaited(_play(video, id)),
                    ),
                  ),
                  if (!_showing)
                    const Center(
                      child: SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: P.text2),
                      ),
                    ),
                ],
              ),
      ),
    );
  }
}

class _VideoRequiresWiFi extends StatelessWidget {
  const _VideoRequiresWiFi();

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: 'Connect over Wi-Fi or Tailscale to view the desktop',
      excludeSemantics: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: const Color(0xD91A1722),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: const Color(0x36CDB9F4)),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.wifi_rounded,
                  size: 11, color: Color(0xFFCCBAF2)),
              const SizedBox(width: 4),
              Text('Wi-Fi required',
                  style: PT.display(10).copyWith(color: Colors.white)),
            ],
          ),
        ),
      ),
    );
  }
}

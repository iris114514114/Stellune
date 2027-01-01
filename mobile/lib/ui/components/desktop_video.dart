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
  });

  final PairedHost host;
  final Uint8List deviceId;
  final Widget placeholder;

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
      setState(_stop);
    } else if (widget.host.useBle || widget.host.address.trim().isEmpty) {
      _notice('Connect over Wi-Fi or Tailscale to view the desktop.');
    } else {
      setState(() => _video = ScreenVideo(widget.host, widget.deviceId));
    }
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
    final video = _video;
    return Semantics(
      button: true,
      label: video == null ? 'Play desktop video' : 'Stop desktop video',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _toggle,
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

import '../ui_language.dart';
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
    this.magnified = false,
    required this.legacyMagnify,
    this.onExpand,
    this.onAspectRatio,
  });

  final PairedHost host;
  final Uint8List deviceId;
  final Widget placeholder;
  final bool expanded;
  final bool magnified;
  final Widget Function(Widget) legacyMagnify;
  final VoidCallback? onExpand;
  final ValueChanged<double>? onAspectRatio;

  static const magnification = 2.0;

  static Widget zoomViewport({
    required Widget child,
    required Size viewport,
    required Size desktop,
    required Offset cursor,
    bool drawCursor = false,
  }) {
    final fitted = applyBoxFit(BoxFit.contain, desktop, viewport).destination;
    final offset = Offset(
      (.5 - cursor.dx).clamp(-.25, .25) * fitted.width * magnification,
      (.5 - cursor.dy).clamp(-.25, .25) * fitted.height * magnification,
    );
    return ClipRect(
      child: Transform.translate(
        offset: offset,
        child: Transform.scale(
          scale: magnification,
          child: drawCursor
              ? CustomPaint(
                  foregroundPainter: _VideoCursor(fitted, cursor),
                  child: child,
                )
              : child,
        ),
      ),
    );
  }

  @override
  State<DesktopVideo> createState() => _DesktopVideoState();
}

class _DesktopVideoState extends State<DesktopVideo>
    with WidgetsBindingObserver {
  ScreenVideo? _video;
  bool _requested = false;
  bool _showing = false;
  bool _failed = false;
  Timer? _resizeTimer;
  ({(int, int)? size, bool magnified})? _pendingProfile;
  DateTime? _resizeAfter;
  Object _surface = Object();
  int? _viewId;
  double _aspectRatio = 16 / 10;
  final _framePointer = ValueNotifier<(int, int)?>(null);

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
    if (widget.expanded && !old.expanded && _canPlay) {
      _requested = true;
    }
    if (widget.expanded != old.expanded) {
      _resizeTimer?.cancel();
      _resizeTimer = null;
      _resizeAfter = DateTime.now().add(const Duration(milliseconds: 350));
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && _requested) setState(_stop);
  }

  void _stop() {
    _resizeTimer?.cancel();
    _resizeTimer = null;
    _requested = false;
    _failed = false;
    _surface = Object();
    _viewId = null;
    _video?.close();
    _video = null;
    _showing = false;
    _framePointer.value = null;
  }

  void _toggle() {
    if (_requested) {
      if (!widget.expanded) setState(_stop);
    } else if (!_canPlay) {
      _notice('Connect over Wi-Fi or Tailscale to view the desktop.');
    } else {
      setState(() {
        _requested = true;
        _failed = false;
      });
    }
  }

  void _matchVideoSize(BoxConstraints constraints, double pixelRatio) {
    if (!_requested) return;
    final magnified = widget.expanded && widget.magnified;
    final scale = pixelRatio * (magnified ? DesktopVideo.magnification : 1);
    final limit = magnified ? 2560 : 1920;
    final size = widget.expanded
        ? (
            (constraints.maxWidth * scale).floor().clamp(64, limit),
            (constraints.maxHeight * scale).floor().clamp(64, limit),
          )
        : null;
    final playingSize = _video?.size;
    // The encoder rounds each dimension to an even number. A layout adjustment
    // from the decoded aspect ratio should not reopen the stream by itself.
    final similarSize = size != null && playingSize != null &&
        (size.$1 - playingSize.$1).abs() <= 4 &&
        (size.$2 - playingSize.$2).abs() <= 4;
    if (_video?.magnified == magnified && (playingSize == size || similarSize)) {
      _resizeTimer?.cancel();
      _resizeTimer = null;
      return;
    }
    final profile = (size: size, magnified: magnified);
    if (_resizeTimer != null && _pendingProfile == profile) return;
    _resizeTimer?.cancel();
    _pendingProfile = profile;
    final remaining = _resizeAfter?.difference(DateTime.now()) ?? Duration.zero;
    final delay = remaining > const Duration(milliseconds: 160)
        ? remaining
        : const Duration(milliseconds: 160);
    _resizeTimer = Timer(delay, () {
      _resizeTimer = null;
      if (!mounted || !_requested) return;
      setState(() {
        _video?.close();
        _video = ScreenVideo(widget.host, widget.deviceId,
            size: size, magnified: magnified);
      });
      final viewId = _viewId;
      if (viewId != null) unawaited(_play(_video!, viewId, replacing: true));
    });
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

  Future<void> _play(ScreenVideo video, int viewId, {bool replacing = false}) async {
    if (video != _video) return;
    final player = MethodChannel('app.airwand/desktop-video/$viewId');
    final startup = Stopwatch()..start();
    var receivedFrame = false;
    try {
      if (replacing) await player.invokeMethod<void>('reset');
      if (video != _video) return;
      await video.play((frame, pointer) async {
        final ready = await player
            .invokeMethod<Object>('frame', frame)
            .timeout(const Duration(seconds: 3));
        if (ready == true || ready is double) {
          receivedFrame = true;
          if (mounted && video == _video) {
            if (ready is double && ready.isFinite && ready > 0) {
              _aspectRatio = ready;
              widget.onAspectRatio?.call(ready);
            }
            _framePointer.value = pointer;
            if (!_showing) setState(() => _showing = true);
          }
        }
        if (!receivedFrame && video == _video && startup.elapsed.inSeconds >= 5) {
          throw TimeoutException('Waiting for a decodable video frame');
        }
      }, onAudio: (samples) async {
        if (receivedFrame && mounted && video == _video) {
          await player.invokeMethod<void>('audio', samples)
              .timeout(const Duration(seconds: 3));
        }
      });
    } catch (_) {
      if (mounted && video == _video) {
        setState(() {
          _stop();
          _failed = true;
        });
      }
    }
  }

  void _notice(String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(context.tr(message))));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stop();
    _framePointer.dispose();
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
    final pixelRatio = MediaQuery.devicePixelRatioOf(context);
    return LayoutBuilder(builder: (context, constraints) {
      _matchVideoSize(constraints, pixelRatio);
      return _picture();
    });
  }

  Widget _picture() {
    final video = _video;
    final surface = _surface;
    return Semantics(
      button: !_requested || !widget.expanded,
      label: !_requested
          ? (_failed ? 'Retry desktop video' : 'Play desktop video')
          : widget.expanded
              ? 'Desktop video'
              : 'Stop desktop video',
      hint: widget.onExpand != null ? 'Touch and hold to enlarge' : null,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: !_requested || !widget.expanded ? _toggle : null,
        onLongPress: widget.onExpand == null ? null : _expand,
        child: !_requested
            ? (_failed ? _failedPreview() : widget.placeholder)
            : Stack(
                fit: StackFit.expand,
                children: [
                  if (video != null)
                    _videoViewport(
                      IgnorePointer(
                        child: UiKitView(
                          key: GlobalObjectKey(surface),
                          viewType: 'app.airwand/desktop-video',
                          onPlatformViewCreated: (id) {
                            final active = _video;
                            if (!mounted || active == null || surface != _surface) {
                              return;
                            }
                            _viewId = id;
                            unawaited(_play(active, id));
                          },
                        ),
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

  Widget _videoViewport(Widget player) {
    if (!widget.magnified) return player;
    return ValueListenableBuilder(
      valueListenable: _framePointer,
      child: player,
      builder: (context, pointer, child) {
        if (pointer == null) return widget.legacyMagnify(child!);
        final (x, y) = pointer;
        final visible = x < 65535 && y < 65535;
        return LayoutBuilder(
          builder: (context, box) => DesktopVideo.zoomViewport(
            child: child!,
            viewport: box.biggest,
            desktop: Size(_aspectRatio, 1),
            cursor: visible ? Offset(x / 65534, y / 65534) : const Offset(.5, .5),
            drawCursor: visible,
          ),
        );
      },
    );
  }

  Widget _failedPreview() {
    return Stack(
      fit: StackFit.expand,
      children: [
        widget.placeholder,
        const ColoredBox(color: Color(0xAD09070E)),
        Center(
          child: Padding(
            padding: const EdgeInsets.all(6),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: PrismGlass(
                radius: 18,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.refresh_rounded, color: Color(0xFFCCBAF2), size: 17),
                    const SizedBox(width: 7),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(context.tr('Video unavailable'), style: PT.display(12).copyWith(color: P.text)),
                        Text(context.tr('Tap to retry'), style: PT.display(10).copyWith(color: P.text2)),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _VideoCursor extends CustomPainter {
  const _VideoCursor(this.desktop, this.position);

  final Size desktop;
  final Offset position;

  @override
  void paint(Canvas canvas, Size size) {
    final topLeft = Alignment.center.inscribe(desktop, Offset.zero & size).topLeft;
    final hotspot = topLeft + Offset(position.dx * desktop.width, position.dy * desktop.height);
    final arrow = Path()
      ..moveTo(0, 0)
      ..lineTo(0, 13)
      ..lineTo(3.6, 9.6)
      ..lineTo(5.5, 13.8)
      ..lineTo(7.5, 12.8)
      ..lineTo(5.6, 8.7)
      ..lineTo(9.7, 8.7)
      ..close();
    canvas.save();
    canvas.translate(hotspot.dx, hotspot.dy);
    canvas.drawPath(arrow, Paint()..color = Colors.white);
    canvas.drawPath(arrow, Paint()
      ..color = Colors.black
      ..style = PaintingStyle.stroke
      ..strokeJoin = StrokeJoin.round
      ..strokeWidth = 1.25);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_VideoCursor oldDelegate) =>
      desktop != oldDelegate.desktop || position != oldDelegate.position;
}

class _VideoRequiresWiFi extends StatelessWidget {
  const _VideoRequiresWiFi();

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: context.tr('Connect over Wi-Fi or Tailscale to view the desktop'),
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
              Text(context.tr('Wi-Fi required'),
                  style: PT.display(10).copyWith(color: Colors.white)),
            ],
          ),
        ),
      ),
    );
  }
}

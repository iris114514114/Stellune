import '../ui_language.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../net/control.dart';
import '../../net/protocol.dart';
import '../../state/scope.dart';
import '../prism/prism.dart';
import 'mode_kit.dart';

/// Media: source card, transport with a chrome play button whose icon
/// morphs, a relative volume slider (sends volume steps), and Presenter.
class MediaView extends StatefulWidget {
  const MediaView({super.key, this.topInset = 0, this.bottomInset = 0});

  final double topInset;
  final double bottomInset;

  @override
  State<MediaView> createState() => _MediaViewState();
}

class _MediaViewState extends State<MediaView> with TickerProviderStateMixin {
  late final AnimationController _pp = AnimationController(
      vsync: this, duration: PrismMotion.release, value: 1);
  late final AnimationController _breath = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1800));
  bool _playing = false;
  bool? _pendingPlaying;
  Timer? _playbackProbe;
  bool _presenter = false;
  String _status = 'Ready';
  int _slides = 0;
  int _flash = 0;
  Timer? _flashT;
  Timer? _mediaPoll;
  ControlClient? _control;
  bool? _reportedPlaying;

  AirWandServices get _s => AirWandScope.of(context);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) _breath.stop();
    final control = _s.control;
    if (identical(control, _control)) return;
    _control?.removeListener(_syncPlayback);
    _control = control..addListener(_syncPlayback);
    _mediaPoll?.cancel();
    control.requestMediaStatus();
    _mediaPoll = Timer.periodic(const Duration(milliseconds: 850), (_) {
      control.requestMediaStatus();
      _syncPlayback();
    });
  }

  void _animatePlayback() {
    _pp.forward(from: 0);
    if (_playing && !MediaQuery.disableAnimationsOf(context)) {
      _breath.forward(from: 0);
    } else {
      _breath.stop();
    }
  }

  void _syncPlayback() {
    final playing = _control?.mediaPlaying;
    if (!mounted) return;
    if (_pendingPlaying != null) {
      if (playing != _pendingPlaying) return;
      _pendingPlaying = null;
      _playbackProbe?.cancel();
    }
    if (playing == _reportedPlaying && (playing == null || playing == _playing)) return;
    setState(() {
      _reportedPlaying = playing;
      if (playing != null && playing != _playing) {
        _playing = playing;
        _animatePlayback();
      } else if (playing == null && _control?.host?.isMac == false && _playing) {
        _playing = false;
        _animatePlayback();
      }
    });
  }

  @override
  void dispose() {
    _playbackProbe?.cancel();
    _mediaPoll?.cancel();
    _control?.removeListener(_syncPlayback);
    _pp.dispose();
    _breath.dispose();
    _flashT?.cancel();
    super.dispose();
  }

  void _media(int id) {
    final s = _s;
    s.control.media(id);
    s.haptics.light();
    setState(() {
      switch (id) {
        case MediaId.playPause:
          _playing = !_playing;
          _animatePlayback();
          if (s.control.host?.isMac == false) {
            _pendingPlaying = _playing;
            _playbackProbe?.cancel();
            _playbackProbe = Timer(const Duration(milliseconds: 1800), () {
              _pendingPlaying = null;
              _syncPlayback();
            });
          }
          _status = 'Play / pause';
          s.control.requestMediaStatus();
        case MediaId.next:
          _status = 'Next track';
        case MediaId.previous:
          _status = 'Previous track';
        case MediaId.volumeUp:
          _status = 'Volume up';
        case MediaId.volumeDown:
          _status = 'Volume down';
      }
    });
  }

  void _slide(int dir) {
    final s = _s;
    s.control.key(dir > 0 ? Hid.right : Hid.left);
    s.haptics.medium();
    _flashT?.cancel();
    setState(() {
      _slides += dir;
      _flash = dir;
    });
    _flashT = Timer(const Duration(milliseconds: 110), () {
      if (mounted) setState(() => _flash = 0);
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = _s;
    final spectrum = activeSpectrum(s);
    final host = activeHost(s);
    final pad = EdgeInsets.fromLTRB(14, widget.topInset + 2, 14, widget.bottomInset);
    return Stack(children: <Widget>[
      Padding(
        padding: pad,
        child: Column(children: <Widget>[
          PrismGlass(
            radius: 24,
            spectrum: spectrum,
            padding: const EdgeInsets.all(14),
            child: Row(children: <Widget>[
              _Art(spectrum: spectrum, breath: _breath),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(context.tr(_playing ? 'Playing' : (_reportedPlaying == false ? 'Paused' : 'System media')),
                        style: uiText(21, weight: FontWeight.w700, tracking: -0.03)),
                    const SizedBox(height: 4),
                    Text('${context.tr('System media')} · ${host?.name ?? context.tr('Computer')}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: uiText(13, color: P.text2)),
                    const SizedBox(height: 8),
                    Cap(_status),
                  ],
                ),
              ),
            ]),
          ),
          Expanded(
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: <Widget>[
                _RoundBtn(
                  icon: Icons.skip_previous_rounded,
                  label: 'Previous track',
                  onTap: () => _media(MediaId.previous),
                ),
                const SizedBox(width: 26),
                Semantics(
                  button: true,
                  label: context.tr(_playing ? 'Pause' : 'Play'),
                  child: Pressable(
                    onTap: () => _media(MediaId.playPause),
                    child: SizedBox.square(
                      dimension: 104,
                      child: ChromeRim(
                        width: 4,
                        child: Stack(fit: StackFit.expand, children: <Widget>[
                          const ColoredBox(color: P.glassStrong),
                          RepaintBoundary(
                            child: CustomPaint(
                              painter: _PlayGlowPainter(spectrum, _breath),
                            ),
                          ),
                          Center(
                            child: AnimatedBuilder(
                              animation: _pp,
                              builder: (context, _) => CustomPaint(
                                size: const Size(34, 34),
                                painter: _PlayPausePainter(
                                  t: PrismMotion.glide.transform(_pp.value),
                                  toPause: _playing,
                                ),
                              ),
                            ),
                          ),
                        ]),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 26),
                _RoundBtn(
                  icon: Icons.skip_next_rounded,
                  label: 'Next track',
                  onTap: () => _media(MediaId.next),
                ),
              ],
            ),
          ),
          SizedBox(
            height: 58,
            child: PrismGlass(
              radius: 22,
              spectrum: spectrum,
              padding: const EdgeInsets.fromLTRB(8, 0, 16, 0),
              child: Row(children: <Widget>[
                Expanded(child: _VolumeButton(
                  icon: Icons.remove_rounded,
                  label: 'Volume down',
                  onTap: () => _media(MediaId.volumeDown),
                )),
                const Icon(Icons.volume_up_outlined, size: 19, color: P.text2),
                Expanded(child: _VolumeButton(
                  icon: Icons.add_rounded,
                  label: 'Volume up',
                  onTap: () => _media(MediaId.volumeUp),
                )),
              ]),
            ),
          ),
          const SizedBox(height: 14),
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: PrismGlass(
              radius: 20,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Row(children: <Widget>[
                const Icon(Icons.co_present_outlined, size: 20, color: P.text2),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(context.tr('Presenter'), style: uiText(15, weight: FontWeight.w600)),
                      const SizedBox(height: 2),
                      Text(context.tr('Two giant Back and Next areas'),
                          style: uiText(12, color: P.text3)),
                    ],
                  ),
                ),
                ModeSwitch(
                  value: _presenter,
                  spectrum: spectrum,
                  onChanged: (v) {
                    if (v) s.haptics.light();
                    setState(() => _presenter = v);
                  },
                ),
              ]),
            ),
          ),
        ]),
      ),
      if (_presenter)
        Positioned.fill(
          child: ColoredBox(
            color: P.bg,
            child: Padding(
              padding: pad,
              child: Column(children: <Widget>[
                Expanded(
                  child: _Zone(
                    title: 'Back',
                    caption: 'Previous slide',
                    top: true,
                    flash: _flash < 0,
                    colors: <Color>[spectrum[0], spectrum[3 % spectrum.length]],
                    onTap: () => _slide(-1),
                  ),
                ),
                const SizedBox(height: 10),
                Expanded(
                  child: _Zone(
                    title: 'Next',
                    caption: 'Next slide',
                    top: false,
                    flash: _flash > 0,
                    colors: <Color>[spectrum[2 % spectrum.length], spectrum[1]],
                    onTap: () => _slide(1),
                  ),
                ),
                const SizedBox(height: 10),
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 2, 0, 4),
                  child: Row(children: <Widget>[
                    Expanded(
                      child: Cap(_slides == 0
                          ? 'Arrow keys · ← →'
                          : 'Moved ${_slides > 0 ? '+' : ''}$_slides slides'),
                    ),
                    Pressable(
                      onTap: () => setState(() => _presenter = false),
                      child: SizedBox(
                        height: 46,
                        child: PrismGlass(
                          radius: 999,
                          padding: const EdgeInsets.symmetric(horizontal: 22),
                          child: Center(
                            child: Text(context.tr('Done'), style: uiText(14, weight: FontWeight.w600)),
                          ),
                        ),
                      ),
                    ),
                  ]),
                ),
              ]),
            ),
          ),
        ),
    ]);
  }
}

class _VolumeButton extends StatelessWidget {
  const _VolumeButton({required this.icon, required this.label, required this.onTap});

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: context.tr(label),
      child: Pressable(
        scale: .88,
        onTap: onTap,
        child: SizedBox(height: 50, child: Icon(icon, color: P.text)),
      ),
    );
  }
}

class _RoundBtn extends StatelessWidget {
  const _RoundBtn({required this.icon, required this.label, required this.onTap});
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: context.tr(label),
      child: Pressable(
        onTap: onTap,
        child: SizedBox.square(
          dimension: 62,
          child: Icon(icon, size: 32, color: P.text),
        ),
      ),
    );
  }
}

class _Art extends StatelessWidget {
  const _Art({required this.spectrum, required this.breath});
  final List<Color> spectrum;
  final Animation<double> breath;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: SizedBox.square(
        dimension: 66,
        child: RepaintBoundary(
          child: CustomPaint(
            painter: _ArtPainter(spectrum, breath),
          ),
        ),
      ),
    );
  }
}

class _ArtPainter extends CustomPainter {
  _ArtPainter(this.s, this.breath) : super(repaint: breath);
  final List<Color> s;
  final Animation<double> breath;

  @override
  void paint(Canvas canvas, Size size) {
    final r = Offset.zero & size;
    canvas.drawRect(
      r,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(0, 1),
          radius: 0.9,
          colors: <Color>[s[1], s[0]],
        ).createShader(r),
    );
    final a = breath.value * 2 * math.pi;
    final w = size.width;
    paintBlob(canvas, Offset(w * (0.3 + 0.08 * math.sin(a)), w * (0.3 + 0.06 * math.cos(a))),
        w * 0.6, s[3 % s.length], 0.95);
    paintBlob(canvas, Offset(w * (0.8 - 0.07 * math.cos(a)), w * (0.7 + 0.05 * math.sin(a))),
        w * 0.6, s[2 % s.length], 0.9);
  }

  @override
  bool shouldRepaint(_ArtPainter old) => old.breath != breath || old.s != s;
}

class _PlayGlowPainter extends CustomPainter {
  _PlayGlowPainter(this.s, this.anim) : super(repaint: anim);
  final List<Color> s;
  final Animation<double> anim;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final a = anim.value * 2 * math.pi;
    final xs = <double>[0.3, 0.55, 0.78];
    final cs = <Color>[s[0], s[2 % s.length], s[3 % s.length]];
    for (var i = 0; i < 3; i++) {
      canvas.save();
      canvas.translate(w * (xs[i] + 0.04 * math.sin(a + i * 2)), w * 1.02);
      canvas.scale(1.3, 0.9);
      paintBlob(canvas, Offset.zero, w * 0.36, cs[i], 0.75);
      canvas.restore();
    }
    final r = Offset.zero & size;
    canvas.drawRect(
      r,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.center,
          colors: <Color>[Color(0x73000000), Color(0x00000000)],
        ).createShader(r),
    );
  }

  @override
  bool shouldRepaint(_PlayGlowPainter old) => old.s != s;
}

/// Morphs two quads between the play triangle and the pause bars, in the
/// prototype's 24-unit icon space.
class _PlayPausePainter extends CustomPainter {
  _PlayPausePainter({required this.t, required this.toPause});
  final double t;
  final bool toPause;

  static const List<List<Offset>> _play = <List<Offset>>[
    <Offset>[Offset(7, 4.6), Offset(13, 8.3), Offset(13, 15.7), Offset(7, 19.4)],
    <Offset>[Offset(13, 8.3), Offset(19.2, 12), Offset(19.2, 12), Offset(13, 15.7)],
  ];
  static const List<List<Offset>> _pause = <List<Offset>>[
    <Offset>[Offset(6.5, 5), Offset(10, 5), Offset(10, 19), Offset(6.5, 19)],
    <Offset>[Offset(14, 5), Offset(17.5, 5), Offset(17.5, 19), Offset(14, 19)],
  ];

  static double _lerp(double a, double b, double t) => a + (b - a) * t;

  @override
  void paint(Canvas canvas, Size size) {
    final from = toPause ? _play : _pause;
    final to = toPause ? _pause : _play;
    final k = size.width / 24;
    final paint = Paint()..color = P.text;
    for (var q = 0; q < 2; q++) {
      final path = Path();
      for (var j = 0; j < 4; j++) {
        final p = Offset(
          _lerp(from[q][j].dx, to[q][j].dx, t) * k,
          _lerp(from[q][j].dy, to[q][j].dy, t) * k,
        );
        if (j == 0) {
          path.moveTo(p.dx, p.dy);
        } else {
          path.lineTo(p.dx, p.dy);
        }
      }
      path.close();
      canvas.drawPath(path, paint);
    }
  }

  @override
  bool shouldRepaint(_PlayPausePainter old) => old.t != t || old.toPause != toPause;
}

class _Zone extends StatelessWidget {
  const _Zone({
    required this.title,
    required this.caption,
    required this.top,
    required this.flash,
    required this.colors,
    required this.onTap,
  });

  final String title;
  final String caption;
  final bool top;
  final bool flash;
  final List<Color> colors;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Pressable(
      scale: 0.98,
      onTap: onTap,
      child: PrismGlass(
        radius: 28,
        child: Stack(fit: StackFit.expand, children: <Widget>[
          AnimatedOpacity(
            opacity: flash ? 0.75 : 0,
            duration: Duration(milliseconds: flash ? 60 : 420),
            child: CustomPaint(painter: _ZoneGlow(colors, top)),
          ),
          Padding(
            padding: const EdgeInsets.all(22),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.end,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Cap(caption),
                Text(context.tr(title),
                    style: uiText(44, weight: FontWeight.w700, tracking: -0.04)
                        .copyWith(height: 0.95)),
              ],
            ),
          ),
        ]),
      ),
    );
  }
}

class _ZoneGlow extends CustomPainter {
  _ZoneGlow(this.c, this.top);
  final List<Color> c;
  final bool top;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    final y = top ? 0.0 : h;
    for (var i = 0; i < 2; i++) {
      canvas.save();
      canvas.translate(w * (i == 0 ? 0.3 : 0.7), y);
      canvas.scale(1.6, 1);
      paintBlob(canvas, Offset.zero, h * 0.55, c[i], 0.9);
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_ZoneGlow old) => old.c != c || old.top != top;
}

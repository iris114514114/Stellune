import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import '../state/settings.dart';
import 'trackpad_engine.dart';

class PadHaptics {
  PadHaptics(this.settings, {bool? native, int Function()? now})
      : _native = native ?? Platform.isIOS,
        _now = now ?? (() => _clock.elapsedMilliseconds);

  final AppSettings settings;
  final bool _native;
  final int Function() _now;
  static final _clock = Stopwatch()..start();
  static const _channel = MethodChannel('app.airwand/trackpad');
  int _lastTexture = -1000;
  int _prepared = -5000;
  double _travel = 0;

  void prepare() {
    if (!settings.haptics || !_native || _now() - _prepared < 2000) return;
    _prepared = _now();
    unawaited(_send('prepare', null));
  }

  Future<bool> _send(String method, List<List<double>>? pulses) async {
    try {
      return await _channel.invokeMethod<bool>(method, pulses) ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  void resetScroll() => _travel = 0;

  void scroll(double distance, {required bool touching}) {
    if (!touching || !settings.haptics || !settings.scrollTicks) {
      resetScroll();
      return;
    }
    _travel += distance.abs();
    if (_travel < 65 || _now() - _lastTexture < 85) return;
    _travel = 0;
    _lastTexture = _now();
    _fire([
      [0, 0.32, 0.82]
    ], subtle: true);
  }

  void release() => _fire([
        [0, 0.57, 0.6]
      ], subtle: true);

  void openDesktopPreview() => _fire([
        [0, 0.82, 0.64],
      ]);

  void rotateDesktopPreview() => _fire([
        [0, 0.58, 0.82],
      ], subtle: true);

  void feedback(TrackpadFeedback kind) {
    if (!settings.haptics || kind == TrackpadFeedback.switchHost) return;
    if (kind == TrackpadFeedback.scrollStart) {
      resetScroll();
      if (!settings.scrollTicks) return;
    }
    if (kind == TrackpadFeedback.zoom && _now() - _lastTexture < 65) return;
    _lastTexture = _now();
    // Time in ms, normalized amplitude, sharpness. Each tap in a double
    // click already has its own event, so emphasize the second only once.
    final List<List<double>> pulses = switch (kind) {
      TrackpadFeedback.tap => [
          [0, 0.94, 0.93],
          [19, 0.36, 0.34]
        ],
      TrackpadFeedback.multiTap => [
          [0, 1, 0.98]
        ],
      TrackpadFeedback.rightClick => [
          [0, 0.98, 0.48],
          [52, 0.7, 0.94]
        ],
      TrackpadFeedback.middleClick => [
          [0, 0.93, 0.25],
          [33, 0.49, 0.48]
        ],
      TrackpadFeedback.dragStart => [
          [0, 1, 0.32],
          [27, 0.52, 0.66]
        ],
      TrackpadFeedback.dragLocked => [
          [0, 0.76, 0.82],
          [65, 0.9, 0.72]
        ],
      TrackpadFeedback.dragEnd => [
          [0, 0.84, 0.96]
        ],
      TrackpadFeedback.zoom => [
          [0, 0.53, 0.72]
        ],
      TrackpadFeedback.gesture => [
          [0, 0.86, 0.45],
          [44, 0.38, 0.9]
        ],
      TrackpadFeedback.scrollStart => [
          [0, 0.55, 0.6]
        ],
      TrackpadFeedback.switchHost => [],
    };
    _fire(pulses,
        subtle: kind == TrackpadFeedback.zoom ||
            kind == TrackpadFeedback.scrollStart);
  }

  void _fire(List<List<double>> pulses, {bool subtle = false}) {
    if (!settings.haptics) return;
    final level = settings.padStrength;
    final gain = const [0.48, 0.75, 1.0][level];
    for (final pulse in pulses) {
      pulse[1] *= gain;
    }
    unawaited(_play(pulses, level, subtle));
  }

  Future<void> _play(List<List<double>> pulses, int level, bool subtle) async {
    if (_native && await _send('play', pulses)) return;
    if (!settings.haptics) return;
    if (subtle) {
      await HapticFeedback.selectionClick();
    } else if (level == 2) {
      await HapticFeedback.heavyImpact();
    } else if (level == 1) {
      await HapticFeedback.mediumImpact();
    } else {
      await HapticFeedback.lightImpact();
    }
  }
}

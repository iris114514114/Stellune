import 'package:airwand/input/pad_haptics.dart';
import 'package:airwand/input/trackpad_engine.dart';
import 'package:airwand/state/settings.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.airwand/trackpad');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late SharedPreferences prefs;
  late AppSettings settings;
  late PadHaptics pad;
  late int time;
  final calls = <MethodCall>[];
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    settings = AppSettings(prefs);
    time = 0;
    pad = PadHaptics(settings, native: true, now: () => time);
    calls.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('strength increases across three levels and persists with ticks', () {
    expect(settings.padStrength, 2);
    double previous = 0;
    for (var i = 0; i < 3; i++) {
      settings.padStrength = i;
      pad.feedback(TrackpadFeedback.tap);
      final double intensity = calls.last.arguments[0][1];
      expect(intensity, greaterThan(previous));
      expect(intensity, lessThanOrEqualTo(1));
      previous = intensity;
    }
    settings.padStrength = 1;
    settings.scrollTicks = false;
    final restored = AppSettings(prefs);
    expect(restored.padStrength, 1);
    expect(restored.scrollTicks, isFalse);
  });

  test('click, secondary click, drag lock and release are distinct', () {
    pad.feedback(TrackpadFeedback.tap);
    pad.feedback(TrackpadFeedback.rightClick);
    pad.feedback(TrackpadFeedback.dragLocked);
    pad.release();
    expect(calls.map((c) => c.arguments.toString()).toSet(), hasLength(4));
    expect(calls[1].arguments[1][0], 52);
    expect(calls[2].arguments[1][0], 65);
    expect(calls.last.arguments, hasLength(1));
  });

  test('master switch silences preparation and all gestures', () {
    settings.haptics = false;
    pad.prepare();
    for (final kind in TrackpadFeedback.values) {
      pad.feedback(kind);
    }
    pad.scroll(120, touching: true);
    pad.release();
    expect(calls, isEmpty);
  });

  test('scroll ticks respect distance, cooldown, touch and preference', () {
    pad.scroll(200, touching: false);
    pad.scroll(64, touching: true);
    expect(calls, isEmpty);
    pad.scroll(1, touching: true);
    time = 84;
    pad.scroll(70, touching: true);
    expect(calls, hasLength(1));
    time = 85;
    pad.scroll(1, touching: true);
    expect(calls, hasLength(2));
    time = 200;
    pad.scroll(500, touching: false);
    settings.scrollTicks = false;
    pad.feedback(TrackpadFeedback.scrollStart);
    pad.scroll(100, touching: true);
    expect(calls, hasLength(2));
    pad.feedback(TrackpadFeedback.tap);
    expect(calls, hasLength(3));
  });
}

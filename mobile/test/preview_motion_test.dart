import 'dart:ui' as ui;

import 'package:airwand/ui/components/desktop_video.dart';
import 'package:airwand/ui/prism/prism.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
      'cursor pixels stay fixed across zoom, rotation, corners and reversals',
      (t) async {
    final key = GlobalKey();
    final surface = GlobalKey();
    Future<void> show(Size size, bool zoom, (int, int) point,
        {bool reduce = false}) async {
      await t.pumpWidget(MediaQuery(
          data: MediaQueryData(disableAnimations: reduce),
          child: Center(
              child: RepaintBoundary(
                  key: key,
                  child: SizedBox.fromSize(
                      size: size,
                      child: PreviewViewport(
                          player: SizedBox.expand(key: surface),
                          pointer: point,
                          aspect: 16 / 9,
                          magnified: zoom))))));
    }

    Future<Rect?> bounds() async {
      final boundary =
          key.currentContext!.findRenderObject() as RenderRepaintBoundary;
      final image = boundary.toImageSync();
      final data = (await t.runAsync(
          () => image.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
      Rect? r;
      for (var y = 0; y < image.height; y++) {
        for (var x = 0; x < image.width; x++) {
          if (data.getUint8((y * image.width + x) * 4 + 3) < 32) continue;
          final pixel = Rect.fromLTWH(x.toDouble(), y.toDouble(), 1, 1);
          r = r?.expandToInclude(pixel) ?? pixel;
        }
      }
      image.dispose();
      return r;
    }

    const mid = (32767, 32767);
    const portrait = Size(180, 320);
    await show(portrait, false, mid);
    final original = surface.currentContext;
    final base = (await bounds())!;
    expect(base.height, inInclusiveRange(14, 17));
    expect(base.width, inInclusiveRange(10, 12));
    for (final size in [portrait, const Size(320, 180)]) {
      for (var i = 0; i < 8; i++) {
        await show(size, i.isEven, mid);
        await t.pump(const Duration(milliseconds: 75));
        final rect = (await bounds())!;
        expect(rect.size, base.size);
        expect((rect.topLeft - size.center(Offset.zero)).distance, lessThan(2));
        expect(surface.currentContext, same(original));
      }
      await t.pumpAndSettle();
      await show(size, true, mid);
      await t.pumpAndSettle();
      expect((await bounds())!.size, base.size);
    }
    for (final x in [0, 65534]) {
      for (final y in [0, 65534]) {
        await show(const Size(320, 180), true, (x, y));
        final r = (await bounds())!;
        expect(r.height, greaterThanOrEqualTo(14));
        expect(r.width, greaterThanOrEqualTo(10));
        expect(x == 0 ? r.left : r.right, x == 0 ? 0 : 320);
        expect(y == 0 ? r.top : r.bottom, y == 0 ? 0 : 180);
      }
    }
    await show(portrait, false, (65535, 65535), reduce: true);
    await t.pump();
    expect(await bounds(), isNull);
    expect(t.binding.transientCallbackCount, 0);
  });

  testWidgets('glass and spectral field sleep, wake on input and settle again',
      (t) async {
    final c = SpectralController();
    var paints = 0;
    c.addListener(() => paints++);
    await t.pumpWidget(MediaQuery(
        data: const MediaQueryData(),
        child: Directionality(
            textDirection: TextDirection.ltr,
            child: PrismGlass(glow: .6, child: SpectralField(controller: c)))));
    await t.pumpAndSettle();
    final before = paints;
    await t.pump(const Duration(seconds: 1));
    expect(paints, before);
    expect(t.binding.transientCallbackCount, 0);
    c.ripple(const Offset(80, 80));
    await t.pump();
    expect(paints, greaterThan(before));
    await t.pumpAndSettle();
    c.setLights([const SpectralLight(id: 1, pos: Offset(30, 40))]);
    await t.pump();
    c.setLights([]);
    await t.pumpAndSettle();
    expect(t.binding.transientCallbackCount, 0);
    await t.pumpWidget(const SizedBox());
    c.dispose();
  });
}

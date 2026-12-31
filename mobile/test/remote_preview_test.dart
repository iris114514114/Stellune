import 'dart:typed_data';
import 'dart:ui' show Size;
import 'package:airwand/net/hosts.dart';
import 'package:airwand/net/protocol.dart';
import 'package:airwand/ui/components/remote_preview.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Windows PONG coordinates include both physical edges and DPI', () {
    final host = PairedHost(
        id: 'a' * 32,
        name: 'PC',
        os: HostOs.windows,
        address: '',
        port: Proto.port,
        key: Uint8List(32),
        pairedAt: DateTime.now());
    final m = RemoteModel()..setHost(host);
    expect(m.live, isFalse);
    final data =
        hexDecode('0000002a014157503100000a0000000640000009ff0000063f00000090');
    final pong = Pong.parse(data)!;
    expect(pong.echoSeq, 42);
    m.syncPreview(host.id, pong.preview!, true);
    expect(m.display, const Size(2560, 1600));
    expect(m.cursor, const Offset(2559, 1599));
    m.move(-100, -100);
    expect(m.cursor, const Offset(2409, 1449));
    m.syncPreview(host.id, pong.preview!, false);
    expect(m.cursor, const Offset(2409, 1449));
    m.move(-9999, -9999);
    expect(m.cursor, Offset.zero);
    m.syncPreview('other', pong.preview!, true);
    expect(m.cursor, Offset.zero);
    m.syncPreview(host.id, const CursorPreview(1920, 1200, 100, 200, 96), true);
    expect(m.display, const Size(1920, 1200));
    expect(m.cursor, const Offset(100, 200));
    m.move(9999, 9999);
    expect(m.cursor, const Offset(1919, 1199));
    // Switch the active screen in place, then switch back. The host is
    // authoritative even while the finger is moving.
    m.syncPreview(
        host.id,
        const CursorPreview(3840, 2160, 960, 540, 192, clientSession: 7),
        false);
    final revision = m.screenRevision;
    m.move(500, 200);
    expect(m.cursor, const Offset(960, 540));
    m.syncPreview(host.id,
        const CursorPreview(1920, 1200, 0, 1199, 144, clientSession: 7), false);
    expect(m.screenRevision, greaterThan(revision));
    expect(m.display, const Size(1920, 1200));
    expect(m.cursor, const Offset(0, 1199));
    final next = m.screenRevision;
    m.syncPreview(host.id,
        const CursorPreview(1920, 1200, 150, 250, 96, clientSession: 7), false);
    expect(m.screenRevision, greaterThan(next));
    expect(m.cursor, const Offset(150, 250));
    m.dispose();
  });
  test('marker fits at every corner in portrait, wide and standard layouts',
      () {
    for (final thumb in const [Size(142, 89), Size(142, 60), Size(50, 89)]) {
      const display = Size(1920, 1200);
      expect(previewPoint(const Offset(959.5, 599.5), display, thumb),
          thumb.center(Offset.zero));
      for (final x in [0.0, 1919.0]) {
        for (final y in [0.0, 1199.0]) {
          final pos = previewPoint(Offset(x, y), display, thumb);
          expect(pos.dx, inInclusiveRange(7.5, thumb.width - 7.5));
          expect(pos.dy, inInclusiveRange(7.5, thumb.height - 7.5));
        }
      }
    }
  });
  test('old hosts and malformed geometry never fabricate a resolution', () {
    for (final s in [
      '0000002a01',
      '0000002a0141575031',
      '0000002a014157503100000a000000064000000a000000063f00000090'
    ]) {
      expect(Pong.parse(hexDecode(s))!.preview, isNull);
    }
  });
}

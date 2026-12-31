import 'dart:typed_data';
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
    expect(m.resolution, isNull);
    final data =
        hexDecode('0000002a014157503100000a0000000640000009ff0000063f00000090');
    final pong = Pong.parse(data)!;
    expect(pong.echoSeq, 42);
    m.syncPreview(host.id, pong.preview!, true);
    expect(m.resolution, '2560×1600');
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
    expect(m.resolution, '1920×1200');
    expect(m.cursor, const Offset(100, 200));
    m.move(9999, 9999);
    expect(m.cursor, const Offset(1919, 1199));
    m.dispose();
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

import 'dart:typed_data';

import 'package:airwand/net/ble.dart';
import 'package:airwand/net/hosts.dart';
import 'package:airwand/net/protocol.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('LAN rediscovery after a restart preserves the saved Tailscale endpoint',
      () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final host = PairedHost(
      id: 'b' * 32,
      name: 'PC',
      os: HostOs.windows,
      address: '100.101.102.103',
      port: 47822,
      key: Uint8List(32),
      pairedAt: DateTime.utc(2027),
    );
    await HostStore(prefs).upsert(host);
    await HostStore(prefs).updateEndpoint(
      host.id, address: '192.168.1.50', port: Proto.port,
    );
    final restored = HostStore(prefs).active!;
    expect(restored.address, host.address);
    expect(restored.port, host.port);
    expect(restored.key, host.key);
  });

  test('BLE handles both channels, short writes and wrapping fragment indices',
      () {
    for (final pairing in [true, false]) {
      for (final limit in [20, 182]) {
        for (final size in [56, 64, 181, 182, 1200]) {
          final bytes = Uint8List.fromList(List.generate(size, (i) => i % 256));
          final frames = bleFragments(bytes, limit, pairing: pairing).toList();
          final decoder = BleAssembler();
          for (final part in frames) {
            expect(part.length, lessThanOrEqualTo(limit));
            expect(decoder.accept(part, pairing: pairing),
                part == frames.last ? bytes : null);
          }
        }
      }
    }
  });

  test('a broken frame is discarded and the next packet can be read', () {
    final decoder = BleAssembler();
    final frames = bleFragments(Uint8List(50), 20).toList();
    expect(decoder.accept(frames.first, pairing: false), isNull);
    expect(decoder.accept(frames.last, pairing: false), isNull);
    expect(decoder.accept([192, 7], pairing: false), [7]);
  });

  test('pairing over Bluetooth preserves the old Wi-Fi address across restarts',
      () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final store = HostStore(prefs);
    final host = PairedHost(
        id: 'a' * 32,
        name: 'PC',
        os: HostOs.windows,
        address: '192.168.1.10',
        port: Proto.port,
        key: Uint8List(32),
        pairedAt: DateTime.now());
    final legacy = host.toJson()..remove('useBle');
    await store.upsert(PairedHost.fromJson(legacy)!);
    expect(store.active!.useBle, isFalse);
    await store
        .upsert(host.copyWith(address: '', bleId: 'device', useBle: true));
    final saved = HostStore(prefs).active!;
    expect(saved.useBle, isTrue);
    expect(saved.address, host.address);
    await store.upsert(saved.copyWith(useBle: false));
    expect(HostStore(prefs).active!.bleId, 'device');
  });
}

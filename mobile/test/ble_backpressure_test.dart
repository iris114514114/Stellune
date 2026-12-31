import 'dart:async';
import 'dart:typed_data';

import 'package:airwand/net/ble.dart';
import 'package:airwand/net/control.dart';
import 'package:airwand/net/hosts.dart';
import 'package:airwand/net/protocol.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

// A controller that accepts one packet, then stalls until the radio gets
// airtime. Decode on the other side to test ordering and displacement.
class _BusyRadio extends BleLink {
  _BusyRadio() : super('pc');
  final started = Completer<void>();
  final resume = Completer<void>();
  final clicked = Completer<void>();
  final secondMove = Completer<void>();
  final received = <OpenedPacket>[];

  @override
  Future<void> open() async {}

  @override
  Future<void> send(List<int> bytes) async {
    final p = await openPacket(Uint8List.fromList(bytes),
        key: SecretKey(Uint8List(32)));
    if (p!.type == MsgType.ping || p.type == MsgType.bye) return;
    if (!started.isCompleted) {
      started.complete();
      await resume.future;
    }
    received.add(p);
    if (p.type == MsgType.move && received.length == 2) secondMove.complete();
    if (p.type == MsgType.click) clicked.complete();
  }
}

class _Gatt extends BleLink {
  _Gatt({super.pairing}) : super('pc');
  final flags = <bool>[];
  final release = Completer<void>();
  final waiting = Completer<void>();

  @override
  Future<void> writeFragment(Uint8List part,
      {required bool withResponse}) async {
    flags.add(withResponse);
    if (withResponse && !waiting.isCompleted) {
      waiting.complete();
      await release.future;
    }
  }
}

PairedHost _pc() => PairedHost(
    id: 'a' * 32,
    name: 'PC',
    os: HostOs.windows,
    address: '',
    port: Proto.port,
    bleId: 'pc',
    useBle: true,
    key: Uint8List(32),
    pairedAt: DateTime.now());

void main() {
  test('stopping after 120 movement frames drains just the final sum',
      () async {
    final radio = _BusyRadio();
    final client =
        ControlClient(deviceId: Uint8List(16), createBle: (_) => radio);
    addTearDown(client.dispose);
    await client.connect(_pc());
    client.move(1, 0);
    await radio.started.future.timeout(const Duration(seconds: 1));
    for (int i = 0; i < 120; i++) {
      client.move(0.5, -1);
      await Future<void>.delayed(Duration.zero);
    }
    radio.resume.complete();
    await radio.secondMove.future.timeout(const Duration(seconds: 1));
    expect(radio.received[1].payload, Payload.move(60, -120));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(radio.received, hasLength(2));
  });

  test('GATT pauses every third write, including across packet boundaries',
      () async {
    final radio = _Gatt();
    await radio.send([1]);
    await radio.send([2]);
    final sending = radio.send(Uint8List(76)); // four 19-byte fragments
    await radio.waiting.future.timeout(const Duration(seconds: 1));
    expect(radio.flags, [false, false, true]);
    radio.release.complete();
    await sending;
    expect(radio.flags, [false, false, true, false, false, true]);
  });

  test('pairing never skips a confirmation', () async {
    final radio = _Gatt(pairing: true);
    radio.release.complete();
    await radio.send(Uint8List(76));
    expect(radio.flags, [true, true, true, true]);
  });

  test('after a Bluetooth stall a click never waits behind old frames',
      () async {
    final radio = _BusyRadio();
    final client =
        ControlClient(deviceId: Uint8List(16), createBle: (_) => radio);
    addTearDown(client.dispose);
    await client.connect(_pc());
    client.button(MouseButton.left, true);
    await radio.started.future.timeout(const Duration(seconds: 1));
    for (int i = 1; i <= 120; i++) {
      client.move(1.25, -0.5);
      client.scroll(0, 2);
      client.aim(i / 1000, 0);
      await Future<void>.delayed(Duration.zero);
    }
    client.button(MouseButton.left, false);
    client.move(-3, 1);
    client.click(MouseButton.left);
    radio.resume.complete();
    await radio.clicked.future.timeout(const Duration(seconds: 2));
    final packets = radio.received;
    expect(packets.length, 7,
        reason: 'One motion batch before release, one after');
    expect(packets.map((p) => p.type), [
      MsgType.button,
      MsgType.move,
      MsgType.scroll,
      MsgType.aim,
      MsgType.button,
      MsgType.move,
      MsgType.click
    ]);
    expect(packets[1].payload, Payload.move(150, -60));
    expect(packets[2].payload, Payload.scroll(0, 240));
    expect(packets[3].payload, Payload.aim(0.12, 0));
    expect(packets[4].payload, Payload.button(MouseButton.left, false));
    expect(packets[5].payload, Payload.move(-3, 1));
    for (var i = 1; i < packets.length; i++) {
      expect(packets[i].seq, greaterThan(packets[i - 1].seq));
    }
  });
}

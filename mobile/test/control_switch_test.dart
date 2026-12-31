import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:airwand/net/ble.dart';
import 'package:airwand/net/control.dart';
import 'package:airwand/net/hosts.dart';
import 'package:airwand/net/protocol.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

class _SlowDisconnect extends BleLink {
  _SlowDisconnect() : super('test');
  final finish = Completer<void>();
  bool closing = false;

  @override
  Future<void> open() async {}

  @override
  Future<void> send(List<int> bytes) async {}

  @override
  Future<void> close() async {
    closing = true;
    await finish.future;
    await super.close();
  }
}

void main() {
  late RawDatagramSocket server;
  late PairedHost pc;
  late ControlClient client;
  late _SlowDisconnect ble;
  late Set<int> ports;
  late bool dropFirstPort;
  late bool live;

  setUp(() async {
    server = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    ble = _SlowDisconnect();
    client = ControlClient(deviceId: Uint8List(16), createBle: (_) => ble);
    pc = PairedHost(
      id: 'a' * 32,
      name: 'PC',
      os: HostOs.windows,
      address: server.address.address,
      port: server.port,
      bleId: 'test',
      key: Uint8List(32),
      pairedAt: DateTime.now(),
    );
    final key = SecretKey(pc.key);
    ports = {};
    dropFirstPort = false;
    live = false;
    server.listen((event) async {
      if (event != RawSocketEvent.read) return;
      final d = server.receive();
      if (d == null) return;
      final ping =
          await openPacket(d.data, key: key, expectDeviceId: client.deviceId);
      if (ping == null || ping.type != MsgType.ping) return;
      ports.add(d.port);
      if (live) {
        expect(ping.payload, CursorPreview.watch);
        for (final (seq, width, session) in [
          (1, 1920, ping.session),
          (3, 3840, ping.session),
          (2, 1920, ping.session),
          (4, 1280, ping.session ^ 1),
          (5, 2560, ping.session),
        ]) {
          final data = ByteData(41)
            ..setUint32(0, ping.seq)
            ..setUint8(4, 1)
            ..setUint32(5, 0x41575032)
            ..setUint32(9, width)
            ..setUint32(13, 1200)
            ..setUint32(17, width - 1)
            ..setUint32(21, 50)
            ..setUint32(25, 144)
            ..setInt32(29, -1920)
            ..setUint32(37, session);
          final reply = await sealPacket(
              deviceId: client.deviceId,
              key: key,
              session: 7,
              seq: seq,
              type: MsgType.pong,
              payload: data.buffer.asUint8List());
          server.send(reply, d.address, d.port);
        }
        return;
      }
      if (dropFirstPort && d.port == ports.first) return;
      final payload = ByteData(29)
        ..setUint32(0, ping.seq)
        ..setUint8(4, 1)
        ..setUint32(5, 0x41575031)
        ..setUint32(9, 2560)
        ..setUint32(13, 1600)
        ..setUint32(17, 2559)
        ..setUint32(21, 1599)
        ..setUint32(25, 144);
      final reply = await sealPacket(
          deviceId: client.deviceId,
          key: key,
          session: 7,
          seq: ping.seq,
          type: MsgType.pong,
          payload: payload.buffer.asUint8List());
      server.send(reply, d.address, d.port);
    });
  });

  tearDown(() {
    ble.finish.complete();
    client.dispose();
    server.close();
  });

  Future<void> waitForWifi({int seconds = 2}) async {
    final firstPong = client.latency.first;
    await client.retarget(pc);
    await firstPong.timeout(Duration(seconds: seconds));
    expect(client.state, LinkState.connected);
  }

  test('Wi-Fi can reconnect before CoreBluetooth finishes disconnecting',
      () async {
    await client.connect(pc);
    await client.latency.first.timeout(const Duration(seconds: 2));
    await client.retarget(pc.copyWith(useBle: true));
    await waitForWifi();
    expect(ble.closing, isTrue);
    expect(ports, hasLength(2));
  });

  test(
      'a settled move gets an encrypted cursor update before the next heartbeat',
      () async {
    final updates = <CursorPreview>[];
    final settledUpdate = Completer<void>();
    client.onPreview = (id, preview, settled) {
      expect(id, pc.id);
      updates.add(preview);
      if (updates.length == 2 && settled) settledUpdate.complete();
    };
    final first = client.latency.first;
    await client.connect(pc);
    await first;
    client.move(10, 3);
    await settledUpdate.future.timeout(const Duration(milliseconds: 850));
    expect(updates.last.x, 2559);
    expect(updates.last.dpi, 144);
  });

  test('lost Wi-Fi automatically retries with a new UDP socket', () async {
    dropFirstPort = true;
    final states = <LinkState>[];
    client.addListener(() => states.add(client.state));
    await client.connect(pc);
    await waitForWifi(seconds: 9);
    expect(states, contains(LinkState.lost));
    expect(ports, hasLength(2));
  });

  test('live screen replacements reject reordered frames and stale sessions',
      () async {
    live = true;
    final done = Completer<void>();
    final widths = <int>[];
    client.onPreview = (id, preview, settled) {
      expect(preview.left, -1920);
      expect(preview.x, preview.width - 1);
      widths.add(preview.width);
      if (preview.width == 2560) done.complete();
    };
    await client.connect(pc);
    await done.future.timeout(const Duration(milliseconds: 850));
    expect(widths, [1920, 3840, 2560]);
  });
}

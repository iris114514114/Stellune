import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show protected;
import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';

import 'protocol.dart';

/// One packet per GATT write when possible. START, END, PAIR and a wrapping
/// 5-bit fragment number are shared with desktop/windows/ble/AirWandBLE.cs.
Iterable<Uint8List> bleFragments(List<int> bytes, int mtu,
    {bool pairing = false}) sync* {
  if (bytes.isEmpty || bytes.length > Proto.maxPacket || mtu < 20) {
    throw ArgumentError('Invalid Bluetooth packet or write length');
  }
  final step = mtu - 1;
  for (int i = 0; i < bytes.length; i += step) {
    final end = (i + step).clamp(0, bytes.length);
    final part = Uint8List(end - i + 1);
    part[0] = (i == 0 ? 128 : 0) |
        (end == bytes.length ? 64 : 0) |
        (pairing ? 32 : 0) |
        ((i ~/ step) & 31);
    part.setRange(1, part.length, bytes, i);
    yield part;
  }
}

class BleAssembler {
  final _bytes = BytesBuilder();
  int _next = -1;

  Uint8List? accept(List<int> part, {required bool pairing}) {
    if (part.length < 2 || ((part.first & 32) != 0) != pairing) return null;
    final flags = part.first;
    if (flags & 128 != 0) {
      _bytes.clear();
      _next = 0;
    }
    if ((flags & 31) != _next ||
        _bytes.length + part.length - 1 > Proto.maxPacket) {
      _next = -1;
      _bytes.clear();
      return null;
    }
    _bytes.add(part.sublist(1));
    _next = (_next + 1) & 31;
    if (flags & 64 == 0) return null;
    _next = -1;
    return _bytes.takeBytes();
  }
}

class BleLink {
  BleLink(this.id, {this.pairing = false});

  static final _radio = FlutterReactiveBle();
  static final _service = Uuid.parse('2ec74320-59a0-47fc-a56f-f1c31118e533');
  static final _channel = Uuid.parse('2ec74321-59a0-47fc-a56f-f1c31118e533');

  static Future<void> _ready() async {
    final state = await _radio.statusStream
        .firstWhere((s) => s != BleStatus.unknown)
        .timeout(const Duration(seconds: 8));
    if (state != BleStatus.ready) {
      throw StateError('Enable Bluetooth and allow Stellune Bluetooth access.');
    }
  }

  static Stream<DiscoveredDevice> scan() async* {
    await _ready();
    yield* _radio.scanForDevices(withServices: [_service]);
  }

  final String id;
  final bool pairing;
  late final _characteristic = QualifiedCharacteristic(
    deviceId: id,
    serviceId: _service,
    characteristicId: _channel,
  );
  final _incoming = StreamController<Uint8List>();
  final _frames = BleAssembler();
  StreamSubscription<ConnectionStateUpdate>? _connection;
  StreamSubscription<List<int>>? _notifications;
  int _writeLength = 20;
  int _unconfirmed = 0;
  bool _closed = false;
  Stream<Uint8List> get incoming => _incoming.stream;
  bool get closed => _closed;

  Future<void> open() async {
    await _ready();
    if (_closed) throw StateError('Connection cancelled');
    final connected = Completer<void>();
    void lost([Object? error]) {
      if (_closed) return;
      if (!connected.isCompleted) {
        connected.completeError(error ?? StateError('Bluetooth disconnected'));
      }
      unawaited(close());
    }

    _connection = _radio.connectToDevice(
      id: id,
      connectionTimeout: const Duration(seconds: 10),
      servicesWithCharacteristicsToDiscover: {
        _service: [_channel]
      },
    ).listen((update) {
      if (update.connectionState == DeviceConnectionState.connected &&
          !connected.isCompleted) {
        connected.complete();
      } else if (update.connectionState == DeviceConnectionState.disconnected) {
        lost();
      }
    }, onError: lost, onDone: lost);
    await connected.future.timeout(const Duration(seconds: 12));
    // On iOS the plugin returns maximumWriteValueLength(.withoutResponse).
    _writeLength =
        (await _radio.requestMtu(deviceId: id, mtu: 185)).clamp(20, 182);
    if (_closed) throw StateError('Bluetooth disconnected');
    _notifications =
        _radio.subscribeToCharacteristic(_characteristic).listen((part) {
      final packet = _frames.accept(part, pairing: pairing);
      if (packet != null && !_closed) _incoming.add(packet);
    }, onError: lost, onDone: lost);
    // The plugin returns before CoreBluetooth has enabled notifications.
    // Only start sending once Windows has registered this subscriber.
    for (var attempt = 0; attempt < 12 && !_closed; attempt++) {
      try {
        await _radio
            .writeCharacteristicWithResponse(_characteristic, value: const [0]);
        return;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
    }
    throw StateError('Bluetooth notifications unavailable');
  }

  Future<void> send(List<int> bytes) async {
    for (final part in bleFragments(bytes, _writeLength, pairing: pairing)) {
      if (_closed) throw StateError('Bluetooth disconnected');
      // A write without response completes at the phone, even when iOS
      // is still buffering it. Bound outstanding writes on the ATT bearer.
      final confirm = pairing || _unconfirmed == 2;
      await writeFragment(part, withResponse: confirm);
      _unconfirmed = confirm ? 0 : _unconfirmed + 1;
    }
  }

  @protected
  Future<void> writeFragment(Uint8List part, {required bool withResponse}) =>
      withResponse
          ? _radio.writeCharacteristicWithResponse(_characteristic, value: part)
          : _radio.writeCharacteristicWithoutResponse(_characteristic, value: part);

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    unawaited(_incoming.close());
    try {
      await _notifications?.cancel().timeout(const Duration(seconds: 2));
    } on TimeoutException {
      // Still release the GATT connection if notification teardown stalls.
    } finally {
      await _connection?.cancel();
    }
  }
}

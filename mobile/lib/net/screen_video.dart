import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'hosts.dart';
import 'protocol.dart';

/// One authenticated video stream. Closing it also stops capture on Windows.
class ScreenVideo {
  ScreenVideo(this.host, this.deviceId, {this.size, this.magnified = false});

  final PairedHost host;
  final Uint8List deviceId;
  final (int, int)? size;
  final bool magnified;
  static const _timeout = Duration(seconds: 5);
  static const _maxFrame = 2 * 1024 * 1024;
  Socket? _socket;
  bool _closed = false;

  void close() {
    _closed = true;
    _socket?.destroy();
    _socket = null;
  }

  Future<void> play(
    Future<void> Function(Uint8List, (int, int)?) onFrame, {
    required Future<void> Function(Uint8List) onAudio,
  }) async {
    final socket =
        await Socket.connect(host.address, host.port, timeout: _timeout);
    if (_closed) {
      socket.destroy();
      return;
    }
    _socket = socket;
    final reader = _VideoReader(socket);
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
      final client = randomBytes(32);
      socket.writeln(jsonEncode({
        't': 'stellune-preview',
        'deviceId': hexEncode(deviceId),
        'nonce': base64Encode(client),
      }));
      final challenge = jsonDecode(utf8.decode(
        await reader.line().timeout(_timeout),
      )) as Map<String, dynamic>;
      final server = base64Decode(challenge['nonce'] as String);
      if (server.length != 32) throw const FormatException('Invalid challenge');
      final dimensions = size;
      final request = jsonEncode({
        'kind': 'preview',
        'audio': true,
        if (dimensions != null) ...{
          'width': dimensions.$1,
          'height': dimensions.$2,
          'fps': 60,
          if (magnified) ...{
            'magnified': true,
            'separatePointer': true,
          },
        },
      });
      final pairedKey = SecretKey(host.key);
      final hmac = Hmac.sha256();
      final mac = await hmac.calculateMac([
        ...utf8.encode('stellune/remote/v1\u0000'),
        1,
        ...client,
        ...server,
        ...utf8.encode(request),
      ], secretKey: pairedKey);
      final key = await Hkdf(hmac: hmac, outputLength: 32).deriveKey(
        secretKey: pairedKey,
        nonce: [...client, ...server],
        info: utf8.encode('stellune/preview/video/v1'),
      );
      if (_closed) return;
      socket.writeln(
          jsonEncode({'body': request, 'mac': base64Encode(mac.bytes)}));

      final aead = Chacha20.poly1305Aead();
      var sequence = 0;
      while (!_closed) {
        final header = await reader.read(4).timeout(_timeout);
        final size = ByteData.sublistView(header).getUint32(0);
        if (size <= 16 || size > _maxFrame) {
          throw const FormatException('Invalid video frame size');
        }
        final data = await reader.read(size).timeout(_timeout);
        final nonce = Uint8List(12);
        ByteData.sublistView(nonce).setUint64(4, sequence++);
        final bytes = await aead.decrypt(
          SecretBox(
            Uint8List.sublistView(data, 0, size - 16),
            nonce: nonce,
            mac: Mac(Uint8List.sublistView(data, size - 16)),
          ),
          secretKey: key,
        );
        if (_closed) break;
        final sample = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
        if (sample.isNotEmpty && sample[0] == 1) {
          await onAudio(Uint8List.sublistView(sample, 1));
        } else if (magnified && sample.isNotEmpty && sample[0] == 2) {
          if (sample.length <= 5) {
            throw const FormatException('Invalid preview pointer frame');
          }
          final pointer = ByteData.sublistView(sample, 1, 5);
          await onFrame(
            Uint8List.sublistView(sample, 5),
            (pointer.getUint16(0), pointer.getUint16(2)),
          );
        } else {
          await onFrame(sample, null);
        }
      }
    } finally {
      close();
      await reader.chunks.cancel();
    }
  }
}

class _VideoReader {
  _VideoReader(Socket socket) : chunks = StreamIterator(socket);

  final StreamIterator<Uint8List> chunks;
  Uint8List _chunk = Uint8List(0);
  int _offset = 0;

  Future<void> _requireBytes() async {
    while (_offset == _chunk.length) {
      if (!await chunks.moveNext()) throw const SocketException('Video ended');
      _chunk = chunks.current;
      _offset = 0;
    }
  }

  Future<Uint8List> line() async {
    final bytes = BytesBuilder(copy: false);
    while (bytes.length < 1024) {
      await _requireBytes();
      final end = _chunk.indexOf(10, _offset);
      final limit = end < 0 ? _chunk.length : end;
      if (bytes.length + limit - _offset > 1024) break;
      bytes.add(Uint8List.sublistView(_chunk, _offset, limit));
      _offset = limit;
      if (end >= 0) {
        _offset++;
        return bytes.takeBytes();
      }
    }
    throw const FormatException('Invalid video handshake');
  }

  Future<Uint8List> read(int length) async {
    final bytes = Uint8List(length);
    var written = 0;
    while (written < length) {
      await _requireBytes();
      final count = (length - written).clamp(0, _chunk.length - _offset);
      bytes.setRange(written, written + count, _chunk, _offset);
      written += count;
      _offset += count;
    }
    return bytes;
  }
}

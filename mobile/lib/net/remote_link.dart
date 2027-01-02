import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'protocol.dart';

bool isTailscaleAddress(InternetAddress address) {
  final bytes = address.rawAddress;
  if (address.type == InternetAddressType.IPv4) {
    return bytes[0] == 100 && bytes[1] >= 64 && bytes[1] < 128;
  }
  return bytes[0] == 0xfd &&
      bytes[1] == 0x7a &&
      bytes[2] == 0x11 &&
      bytes[3] == 0x5c &&
      bytes[4] == 0xa1 &&
      bytes[5] == 0xe0;
}

class RemoteSignaling {
  RemoteSignaling(this.address, this.port, this.deviceId, this.key);

  final InternetAddress address;
  final int port;
  final Uint8List deviceId;
  final SecretKey key;

  static final _hmac = Hmac.sha256();
  static final _context = utf8.encode('stellune/remote/v1\u0000');
  static const _timeout = Duration(seconds: 3);

  Future<Map<String, dynamic>> request(
    Map<String, String> request, {
    Duration responseTimeout = _timeout,
  }) async {
    final socket = await Socket.connect(address, port, timeout: _timeout);
    final frames = StreamIterator<String>(_frames(socket));
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
      final client = randomBytes(32);
      socket.writeln(jsonEncode({
        't': 'stellune-remote',
        'deviceId': hexEncode(deviceId),
        'nonce': base64Encode(client),
      }));
      final challenge = await _next(frames);
      final server = base64Decode(challenge['nonce'] as String);
      if (server.length != 32) throw const FormatException('Invalid challenge');
      final body = jsonEncode(request);
      final mac = await _sign(1, client, server, body);
      socket
          .writeln(jsonEncode({'body': body, 'mac': base64Encode(mac.bytes)}));

      final response = await _next(frames, timeout: responseTimeout);
      final responseBody = response['body'] as String;
      final received = Mac(base64Decode(response['mac'] as String));
      if (received != await _sign(2, client, server, responseBody)) {
        throw const FormatException('Invalid remote response');
      }
      return jsonDecode(responseBody) as Map<String, dynamic>;
    } finally {
      socket.destroy();
      await frames.cancel();
    }
  }

  Future<Mac> _sign(
          int direction, List<int> client, List<int> server, String body) =>
      _hmac.calculateMac(
        [..._context, direction, ...client, ...server, ...utf8.encode(body)],
        secretKey: key,
      );

  static Stream<String> _frames(Socket socket) async* {
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in socket) {
      var start = 0;
      for (var end = 0; end < chunk.length; end++) {
        if (chunk[end] != 10) continue;
        buffer.add(Uint8List.sublistView(chunk, start, end));
        if (buffer.length > 32768) {
          throw const FormatException('Remote frame too large');
        }
        yield utf8.decode(buffer.takeBytes());
        start = end + 1;
      }
      buffer.add(Uint8List.sublistView(chunk, start));
      if (buffer.length > 32768) {
        throw const FormatException('Remote frame too large');
      }
    }
  }

  static Future<Map<String, dynamic>> _next(
    StreamIterator<String> frames, {
    Duration timeout = _timeout,
  }) async {
    if (!await frames.moveNext().timeout(timeout)) {
      throw const FormatException('Remote connection closed');
    }
    return jsonDecode(frames.current) as Map<String, dynamic>;
  }
}

/// Direct-only WebRTC link. A paired Tailscale peer provides signaling and the
/// existing Stellune datagrams travel unchanged over the binary data channel.
class DirectControlLink {
  DirectControlLink(this._signal);

  static const _platformTimeout = Duration(seconds: 3);
  static const _gatherTimeout = Duration(seconds: 3);
  static const _answerTimeout = Duration(seconds: 6);
  static const _iceCheckTimeout = Duration(seconds: 6);
  final RemoteSignaling _signal;
  RTCPeerConnection? _peer;
  RTCDataChannel? _channel;
  final _opened = Completer<bool>();
  bool _closed = false;

  Future<void> open(void Function(Uint8List) onPacket) async {
    final peer = await createPeerConnection({
      'iceServers': [
        {'urls': 'stun:stun.cloudflare.com:3478'},
      ],
      'iceTransportPolicy': 'all',
      'iceCandidatePoolSize': 0,
    });
    if (_closed) {
      await peer.dispose();
      throw StateError('Direct link closed');
    }
    _peer = peer;
    final gathered = Completer<void>();
    peer.onIceGatheringState = (state) {
      if (state == RTCIceGatheringState.RTCIceGatheringStateComplete &&
          !gathered.isCompleted) {
        gathered.complete();
      }
    };
    final channel = await peer.createDataChannel(
      'stellune-control',
      RTCDataChannelInit()
        ..ordered = false
        ..maxRetransmits = 0,
    );
    if (_closed) {
      await channel.close();
      throw StateError('Direct link closed');
    }
    _channel = channel;
    channel.onDataChannelState = (state) {
      if (_opened.isCompleted) return;
      if (state == RTCDataChannelState.RTCDataChannelOpen) {
        _opened.complete(true);
      } else if (state == RTCDataChannelState.RTCDataChannelClosed) {
        _opened.complete(false);
      }
    };
    channel.onMessage = (message) {
      if (!_closed && message.isBinary) onPacket(message.binary);
    };

    final proposal = await peer.createOffer().timeout(_platformTimeout);
    await peer.setLocalDescription(proposal).timeout(_platformTimeout);
    await gathered.future.timeout(_gatherTimeout, onTimeout: () {});
    if (_closed) throw StateError('Direct link closed');
    final local = await peer.getLocalDescription().timeout(_platformTimeout);
    final offer = local?.sdp;
    if (offer == null) throw StateError('Missing direct offer');
    final answer = await _signal.request(
      {'kind': 'offer', 'sdp': _directSdp(offer)},
      responseTimeout: _answerTimeout,
    );
    if (_closed) throw StateError('Direct link closed');
    await peer
        .setRemoteDescription(
          RTCSessionDescription(_directSdp(answer['sdp'] as String), 'answer'),
        )
        .timeout(_platformTimeout);
    // Let ICE check the candidate pairs after both descriptions are in place.
    // STUN discovery and signaling have separate deadlines.
    if (channel.state != RTCDataChannelState.RTCDataChannelOpen &&
        !await _opened.future.timeout(
          _iceCheckTimeout,
          onTimeout: () => throw TimeoutException('WebRTC ICE connectivity'),
        )) {
      throw StateError('Direct channel closed');
    }
  }

  static String _directSdp(String sdp) {
    return sdp.split('\n').where((line) {
      if (!line.startsWith('a=candidate:')) return true;
      final fields = line.trim().split(RegExp(r'\s+'));
      if (fields.length < 8 || fields[7] == 'relay') return false;
      final address = InternetAddress.tryParse(fields[4]);
      return address == null || !isTailscaleAddress(address);
    }).join('\n');
  }

  Future<void> send(Uint8List bytes) async {
    final channel = _channel;
    if (_closed || channel?.state != RTCDataChannelState.RTCDataChannelOpen) {
      throw StateError('Direct control channel is closed');
    }
    await channel!.send(RTCDataChannelMessage.fromBinary(bytes));
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (!_opened.isCompleted) _opened.complete(false);
    final channel = _channel;
    final peer = _peer;
    try {
      await channel?.close();
    } finally {
      await peer?.dispose();
    }
  }
}

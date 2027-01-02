// Encrypted UDP control channel (PROTOCOL.md §3).
//
// One RawDatagramSocket per Wi-Fi connection. PONGs arrive on the same socket.
// On Wi-Fi, high-rate messages (MOVE, SCROLL, AIM) are coalesced per
// vsync (120 Hz on 120 Hz phones): calls made inside a frame (the trackpad
// engine already coalesces per frame) go out in a microtask of that same
// frame; calls from outside a frame (sensor events) wait for the next frame
// callback, with a timer fallback when no frames are being produced.
// On BLE, coalesce until both the previous write and pacing delay finish. The
// f32 rounding remainder of every MOVE / SCROLL is carried to the next one,
// so no motion is ever lost. Discrete messages flush pending motion first so
// ordering is preserved. Every packet
// goes through a single async chain so `seq` hits the wire strictly in order.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart' show ChangeNotifier, debugPrint;
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;

import 'ble.dart';
import 'hosts.dart';
import 'protocol.dart';
import 'remote_link.dart';

enum LinkState { idle, connecting, connected, lost }

enum ControlRoute {
  bluetooth('Bluetooth', 'BLE'),
  network('Wi-Fi', 'WI-FI'),
  checking('Trying peer-to-peer', 'P2P…'),
  peerToPeer('Peer-to-peer', 'P2P'),
  tailscale('Tailscale', 'TAILSCALE'),
  tailscaleDirect('Tailscale direct', 'DIRECT'),
  tailscaleRelay('Tailscale relay', 'RELAY');

  const ControlRoute(this.label, this.shortLabel);
  final String label;
  final String shortLabel;
}

class ControlClient extends ChangeNotifier {
  ControlClient({required this.deviceId, BleLink Function(String)? createBle})
      : _createBle = createBle ?? BleLink.new;

  final Uint8List deviceId;
  final BleLink Function(String) _createBle;

  /// Fallback when no vsync arrives (app idle, no frames scheduled).
  static const Duration _flushFallback = Duration(milliseconds: 12);

  RawDatagramSocket? _socket;
  BleLink? _ble;
  DirectControlLink? _direct;
  bool _directReady = false;
  RemoteSignaling? _remote;
  bool _checkingRoute = false;
  int _nextRouteCheckUs = 0;
  ControlRoute? _route;
  String? _relayRegion;
  bool _bleReady = false;
  Timer? _retry;
  StreamSubscription<RawSocketEvent>? _socketSub;

  PairedHost? _host;
  InternetAddress? _target;
  SecretKey? _key;
  int _session = 0;
  int _lastMediaReply = 0;
  bool? _mediaPlaying;
  int? _lastMediaSample;
  int _seq = 0;
  bool _suspended = false;
  bool _networkBackgrounded = false;
  Timer? _resumeProbe;
  bool _disposed = false;

  Timer? _pingTimer;
  Timer? _settlePing;
  int _lastMoveUs = -1000000;
  int _lastPreviewUs = -1;
  int? _previewHostSession;
  int _previewSeq = 0;
  int? _previewEcho;
  void Function(String hostId, CursorPreview preview, bool settled)? onPreview;
  int _pingTicks = 0;
  final Stopwatch _clock = Stopwatch()..start();
  final Map<int, int> _pingSentUs = <int, int>{};
  int? _lastPongUs;
  int? _latencyMs;
  LinkState _state = LinkState.idle;

  final StreamController<int> _latency = StreamController<int>.broadcast();

  Future<void> _chain = Future<void>.value();

  // Coalesced motion.
  double _moveX = 0, _moveY = 0;
  double _scrollX = 0, _scrollY = 0;
  double? _aimYaw, _aimPitch;
  Timer? _flushTimer;
  bool _flushScheduled = false;
  Object? _bleFlush;
  int _nextBleMotionUs = 0;
  final Float32List _f32 = Float32List(1);

  /// Called when a PONG reports a different OS than stored.
  void Function(String hostId, HostOs os)? onHostOs;

  PairedHost? get host => _host;
  LinkState get state => _state;
  bool get isConnected => _state == LinkState.connected;
  ControlRoute? get route => _route;
  String? get relayRegion => _relayRegion;

  /// Last measured round trip in ms (null until the first PONG).
  int? get latencyMs => _latencyMs;
  bool? get mediaPlaying {
    final sampled = _lastMediaSample;
    if (!isConnected || sampled == null ||
        _clock.elapsedMicroseconds - sampled > 3000000) return null;
    return _mediaPlaying;
  }

  /// Round-trip latency in ms, one value per PONG.
  Stream<int> get latency => _latency.stream;

  // ------------------------------------------------------------ lifecycle

  /// Starts talking to [host] with a fresh session (seq restarts at 1).
  Future<void> connect(PairedHost host) => _connect(host);

  Future<void> reconnect(PairedHost host) =>
      _connect(host, recovery: true);

  Future<void> _connect(PairedHost host, {bool recovery = false, bool tryDirect = true}) async {
    _resumeProbe?.cancel();
    final sameHost = _host?.id == host.id;
    if (!recovery && sameHost && _sameEndpoint(host) && isConnected &&
        identical(_host?.key, host.key)) {
      _host = host;
      return;
    }
    if (_host != null) {
      _sendBye(); // captured with the old host's key/address/session
    }
    _stopPinging();
    _closeBle();
    _closeDirect();
    _retireSocket();
    _route = host.useBle ? ControlRoute.bluetooth : ControlRoute.network;
    _relayRegion = null;
    _host = host;
    _key = SecretKey(List<int>.of(host.key));
    _target = null;
    _session = randomU32();
    _lastMediaReply = 0;
    _lastMediaSample = null;
    _seq = 0;
    _pingSentUs.clear();
    _lastMoveUs = -1000000;
    _lastPreviewUs = -1;
    _previewHostSession = _previewEcho = null;
    _previewSeq = 0;
    _lastPongUs = null;
    _latencyMs = null;
    _setState(LinkState.connecting);
    final session = _session;
    if (host.useBle) {
      if (!_suspended) await _connectBle(host.bleId!);
      return;
    }
    final target = await _resolve(host.address);
    if (_session != session || _host == null || _disposed) return;
    if (_suspended) return;
    if (target != null && !host.isMac && isTailscaleAddress(target)) {
      final remote = _remote = RemoteSignaling(target, host.port, deviceId, _key!);
      if (tryDirect) {
        _route = ControlRoute.checking;
        _notify();
        final direct = _direct = DirectControlLink(remote);
        try {
          await direct.open((bytes) {
            if (_direct == direct && _directReady) _onPacket(bytes);
          }).timeout(const Duration(seconds: 20));
          if (_direct != direct || _session != session || _disposed || _suspended) return;
          _directReady = true;
          _route = ControlRoute.peerToPeer;
        } catch (e) {
          if (_direct != direct || _session != session || _disposed || _suspended) return;
          _direct = null;
          _disposeDirect(direct);
          debugPrint('Stellune direct link unavailable: ${e.runtimeType}');
        }
      }
      if (!_directReady) _route = ControlRoute.tailscale;
      _notify();
    }
    _target = target;
    _startPinging();
  }

  void _disposeDirect(DirectControlLink link) {
    unawaited(link.close().catchError((Object error) {
      debugPrint('Stellune direct link close: ${error.runtimeType}');
    }));
  }

  void _closeDirect() {
    final direct = _direct;
    final wasReady = _directReady;
    _direct = null;
    _directReady = false;
    _remote = null;
    _checkingRoute = false;
    _nextRouteCheckUs = 0;
    if (direct == null) return;
    if (wasReady) {
      _chain = _chain.then((_) => _disposeDirect(direct));
    } else {
      _disposeDirect(direct);
    }
  }

  Future<void> _refreshRemoteRoute() async {
    final remote = _remote;
    final now = _clock.elapsedMicroseconds;
    if (remote == null || _directReady || _checkingRoute || now < _nextRouteCheckUs) return;
    _checkingRoute = true;
    _nextRouteCheckUs = now + 5000000;
    try {
      final status = await remote.request({'kind': 'route'});
      if (_remote != remote || _directReady || _disposed || _suspended) return;
      _route = switch (status['path']) {
        'direct' => ControlRoute.tailscaleDirect,
        'derp' || 'peer-relay' => ControlRoute.tailscaleRelay,
        _ => ControlRoute.tailscale,
      };
      final region = status['region'];
      _relayRegion = region is String ? region : null;
      _notify();
    } catch (_) {
      if (_remote != remote || _disposed || _suspended) return;
      _route = ControlRoute.tailscale;
      _relayRegion = null;
      _nextRouteCheckUs = now + 15000000;
      _notify();
    } finally {
      if (_remote == remote) _checkingRoute = false;
    }
  }

  Future<void> _connectBle(String id) async {
    final link = _ble = _createBle(id);
    link.incoming.listen((bytes) {
      if (_ble == link) _onPacket(bytes);
    }, onDone: () => _lostBle(link));
    try {
      await link.open().timeout(const Duration(seconds: 20));
      if (_ble != link || link.closed) return;
      _bleReady = true;
      _startPinging();
    } catch (e) {
      debugPrint('AirWand Bluetooth: $e');
      _lostBle(link);
    }
  }

  void _lostBle(BleLink link) {
    if (_ble != link) return;
    _stopPinging();
    _closeBle();
    _setState(LinkState.lost);
    _retry = Timer(const Duration(seconds: 3), () {
      final host = _host;
      if (host != null && host.useBle && !_suspended && !_disposed) connect(host);
    });
  }

  void _closeBle() {
    _retry?.cancel();
    final old = _ble;
    if (old != null) {
      _flushTimer?.cancel();
      _flushTimer = null;
      _bleFlush = null;
      _nextBleMotionUs = 0;
      _moveX = _moveY = _scrollX = _scrollY = 0;
      _aimYaw = _aimPitch = null;
    }
    _ble = null;
    _bleReady = false;
    if (old != null) {
      // Start the disconnect after BYE, but never make UDP wait for
      // CoreBluetooth to finish cancelling a subscription.
      _chain = _chain.then((_) {
        unawaited(old.close().catchError((Object error) {
          debugPrint('AirWand BLE disconnect: $error');
        }));
      });
    }
  }

  /// The host's address/port changed (learned from discovery).
  Future<void> retarget(PairedHost host) async {
    if (_host?.id != host.id) return;
    if (!_sameEndpoint(host) || !identical(_host?.key, host.key)) {
      await connect(host);
      return;
    }
    _host = host;
  }

  bool _sameEndpoint(PairedHost h) =>
      _host?.useBle == h.useBle && (h.useBle
          ? _host!.bleId == h.bleId
          : _host!.address == h.address && _host!.port == h.port);

  /// Stops sending and says BYE (app backgrounded / control screen closed).
  void suspend({bool keepNetwork = false}) {
    _resumeProbe?.cancel();
    if (keepNetwork && _host?.useBle == false && !_suspended) {
      if (!_networkBackgrounded) {
        _networkBackgrounded = true;
        _sendBye();
      }
      return;
    }
    _networkBackgrounded = false;
    if (_suspended) return;
    _suspended = true;
    _stopPinging();
    _sendBye();
    _closeBle();
    _closeDirect();
    _retireSocket();
    _setState(LinkState.idle);
  }

  /// Probes a retained network route immediately or reconnects a suspended link.
  void resume() {
    if (_networkBackgrounded) {
      _networkBackgrounded = false;
      final host = _host;
      if (host == null || host.useBle) return;
      final session = _session;
      final started = _clock.elapsedMicroseconds;
      _pingSentUs.clear();
      _startPinging();
      _resumeProbe = Timer(const Duration(milliseconds: 750), () {
        if (_session != session || _networkBackgrounded || _disposed ||
            (_lastPongUs ?? -1) >= started) return;
        if (_directReady || _target == null) {
          unawaited(_connect(host, recovery: true, tryDirect: false));
        } else {
          _retireSocket();
          _ping();
        }
      });
      return;
    }
    if (!_suspended) return;
    _suspended = false;
    if (_host == null) return;
    connect(_host!);
  }

  /// Leaves the current host entirely.
  void disconnect() {
    _resumeProbe?.cancel();
    _networkBackgrounded = false;
    _stopPinging();
    _sendBye();
    _closeBle();
    _closeDirect();
    _retireSocket();
    _host = null;
    _route = null;
    _relayRegion = null;
    _key = null;
    _target = null;
    _setState(LinkState.idle);
  }

  // -------------------------------------------------------- send helpers

  void move(double dx, double dy) {
    if (!dx.isFinite || !dy.isFinite) return;
    _lastMoveUs = _clock.elapsedMicroseconds;
    _settlePing?.cancel();
    _moveX += dx;
    _moveY += dy;
    _scheduleFlush();
  }

  void scroll(double dx, double dy) {
    if (!dx.isFinite || !dy.isFinite) return;
    _scrollX += dx;
    _scrollY += dy;
    _scheduleFlush();
  }

  void aim(double yaw, double pitch) {
    if (!yaw.isFinite || !pitch.isFinite) return;
    _aimYaw = yaw;
    _aimPitch = pitch;
    _scheduleFlush();
  }

  void button(int button, bool down) {
    _flushMotion();
    _send(MsgType.button, Payload.button(button, down));
  }

  void click(int button, [int count = 1]) {
    _flushMotion();
    _send(MsgType.click, Payload.click(button, count));
  }

  void gesture(int id) {
    _flushMotion();
    _send(MsgType.gesture, Payload.gesture(id));
  }

  void key(int usage, {int mods = KeyMods.none, int action = KeyAction.tap}) {
    _flushMotion();
    _send(MsgType.key, Payload.key(action, mods, usage));
  }

  void text(String text) {
    if (text.isEmpty) return;
    _flushMotion();
    for (final chunk in Payload.splitText(text)) {
      _send(MsgType.text, Payload.text(chunk));
    }
  }

  void media(int id) {
    _flushMotion();
    _send(MsgType.media, Payload.media(id));
  }

  void requestMediaStatus() {
    if (isConnected && _host?.isMac == false) _send(MsgType.mediaQuery);
  }

  // ------------------------------------------------------------ internals

  static SchedulerBinding? _scheduler() {
    try {
      return SchedulerBinding.instance;
    } catch (_) {
      return null; // no binding (plain unit tests)
    }
  }

  void _scheduleFlush() {
    if (_ble != null) {
      if (_bleFlush != null) return;
      final token = _bleFlush = Object();
      // Keep accumulating in the existing per-axis fields while the previous
      // write is in flight. Discrete input flushes synchronously and invalidates
      // this callback, so movement cannot cross a button or session boundary.
      _chain.then((_) {
        if (_bleFlush != token) return;
        final wait = _nextBleMotionUs - _clock.elapsedMicroseconds;
        if (wait <= 0) {
          _flushMotion();
        } else {
          _flushTimer = Timer(Duration(microseconds: wait), () {
            if (_bleFlush == token) _flushMotion();
          });
        }
      });
      return;
    }
    if (_flushScheduled) return;
    _flushScheduled = true;
    final b = _scheduler();
    if (b == null || b.schedulerPhase != SchedulerPhase.idle) {
      // Inside a frame (or no scheduler): send in this frame, coalescing
      // everything queued in the same turn.
      scheduleMicrotask(_flushFrame);
      return;
    }
    b.scheduleFrameCallback((_) => _flushFrame());
    _flushTimer?.cancel();
    _flushTimer = Timer(_flushFallback, _flushFrame);
  }

  void _flushFrame() {
    if (_flushScheduled) _flushMotion();
  }

  /// Rounds to f32 (the wire format) so the remainder can be carried.
  double _asF32(double v) {
    _f32[0] = v;
    return _f32[0];
  }

  void _flushMotion() {
    if (_bleFlush != null) {
      _bleFlush = null;
      // Match the 15 ms connection interval requested by AirWandBLE.
      // A slow acknowledgement naturally stretches this period.
      _nextBleMotionUs = _clock.elapsedMicroseconds + 15000;
    }
    _flushTimer?.cancel();
    _flushTimer = null;
    _flushScheduled = false;
    if (_moveX != 0 || _moveY != 0) {
      final x = _asF32(_moveX), y = _asF32(_moveY);
      if (x != 0 || y != 0) {
        _send(MsgType.move, Payload.move(x, y));
        _moveX -= x;
        _moveY -= y;
      }
      // Sub-f32 residue below one millionth of a point is not worth a packet.
      if (_moveX.abs() < 1e-6) _moveX = 0;
      if (_moveY.abs() < 1e-6) _moveY = 0;
    }
    if (_scrollX != 0 || _scrollY != 0) {
      final x = _asF32(_scrollX), y = _asF32(_scrollY);
      if (x != 0 || y != 0) {
        _send(MsgType.scroll, Payload.scroll(x, y));
        _scrollX -= x;
        _scrollY -= y;
      }
      if (_scrollX.abs() < 1e-6) _scrollX = 0;
      if (_scrollY.abs() < 1e-6) _scrollY = 0;
    }
    final yaw = _aimYaw, pitch = _aimPitch;
    if (yaw != null && pitch != null) {
      _send(MsgType.aim, Payload.aim(yaw, pitch));
      _aimYaw = null;
      _aimPitch = null;
    }
  }

  void _startPinging() {
    _pingTimer?.cancel();
    _pingTicks = 0;
    _ping();
    _pingTimer = Timer.periodic(Proto.pingInterval, (_) {
      if (_networkBackgrounded) {
        _ping();
        return;
      }
      _pingTicks++;
      _checkLiveness();
      final host = _host;
      if (_state == LinkState.lost && _directReady && host != null) {
        unawaited(_connect(host, recovery: true, tryDirect: false));
        return;
      }
      if (_state == LinkState.lost && _host?.useBle == false &&
          _pingTicks % 5 == 0) {
        _retireSocket();
      }
      _ping();
    });
  }

  void _stopPinging() {
    _settlePing?.cancel();
    _pingTimer?.cancel();
    _pingTimer = null;
  }

  void _ping() {
    if (_host == null || _suspended) return;
    final seq = _enqueue(MsgType.ping,
        onPreview != null && !_host!.isMac ? CursorPreview.watch : const <int>[]);
    if (seq == null) return;
    final now = _clock.elapsedMicroseconds;
    _pingSentUs[seq] = now;
    // Keep the map small: forget pings older than 10 s.
    _pingSentUs.removeWhere((_, t) => t < now - 10000000);
  }

  void _sendBye() {
    if (_host == null || _key == null) return;
    _flushMotion();
    _send(MsgType.bye);
  }

  void _checkLiveness() {
    final last = _lastPongUs;
    final now = _clock.elapsedMicroseconds;
    if (last != null &&
        now - last <= Proto.connectedWindow.inMicroseconds) {
      _setState(LinkState.connected);
    } else if (_state == LinkState.connected ||
        // Count timer ticks, not seq: seq does not advance while the address
        // is unresolved, which would leave the pill on "Connecting" forever.
        (_state == LinkState.connecting && _pingTicks > 4)) {
      _setState(LinkState.lost);
    }
  }

  void _send(int type, [List<int> payload = const <int>[]]) {
    _enqueue(type, payload);
  }

  /// Queues one packet and returns its seq (or null if nothing to send to).
  ///
  /// Key, address, session and seq are captured synchronously; the serial
  /// chain then seals and sends in exactly the enqueue order, so seq always
  /// increases on the wire even though encryption is async.
  int? _enqueue(int type, List<int> payload) {
    final key = _key;
    final target = _target;
    final host = _host;
    final link = _ble;
    final direct = _directReady ? _direct : null;
    if (key == null || host == null || _disposed ||
        (host.useBle ? !_bleReady || link == null : target == null)) {
      return null;
    }
    final session = _session;
    final seq = _seq = (_seq + 1) & 0xffffffff;
    final port = host.port;
    _chain = _chain.then((_) async {
      try {
        if (link != null && (link.closed || (link != _ble && type != MsgType.bye))) return;
        if (direct != null && direct != _direct && type != MsgType.bye) return;
        final packet = await sealPacket(
          deviceId: deviceId,
          key: key,
          session: session,
          seq: seq,
          type: type,
          payload: payload,
        );
        if (link != null) {
          await link.send(packet).timeout(const Duration(seconds: 2));
        } else if (direct != null) {
          await direct.send(packet).timeout(const Duration(milliseconds: 300));
        } else {
          final socket = await _ensureSocket();
          if (socket == null) return;
          try {
            socket.send(packet, target!, port);
          } on SocketException {
            _closeSocket(socket);
            rethrow;
          }
        }
        // Query once after the final MOVE. Keep feedback out of the hot
        // path, especially when the radio is sharing airtime with audio.
        if (type == MsgType.move && session == _session && !_disposed &&
            !_suspended && _host != null && onPreview != null && _previewEcho == null) {
          _lastMoveUs = _clock.elapsedMicroseconds;
          _settlePing?.cancel();
          _settlePing = Timer(const Duration(milliseconds: 100), _ping);
        }
      } catch (e) {
        if (link != null) _lostBle(link);
        if (direct != null && direct == _direct && session == _session &&
            !_suspended && !_disposed && type != MsgType.bye) {
          unawaited(_connect(host, recovery: true, tryDirect: false));
        }
        debugPrint('AirWand send failed: $e');
      }
    });
    return seq;
  }

  // Socket creation and retirement are serialized with sends, including BYE.
  void _retireSocket() {
    _chain = _chain.then((_) {
      final socket = _socket;
      if (socket != null) _closeSocket(socket);
    });
  }

  void _closeSocket(RawDatagramSocket socket) {
    if (_socket != socket) return;
    _socket = null;
    unawaited(_socketSub?.cancel());
    _socketSub = null;
    socket.close();
  }

  Future<RawDatagramSocket?> _ensureSocket() async {
    if (_socket != null) return _socket;
    final s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    _socket = s;
    _socketSub = s.listen((event) => _onSocketEvent(s, event),
        onDone: () => _closeSocket(s), onError: (Object e) {
      debugPrint('AirWand control socket error: $e');
      _closeSocket(s);
    });
    return s;
  }

  void _onSocketEvent(RawDatagramSocket s, RawSocketEvent event) {
    if (_socket != s) return;
    if (event == RawSocketEvent.closed || event == RawSocketEvent.readClosed) {
      _closeSocket(s);
      return;
    }
    if (event != RawSocketEvent.read) return;
    while (true) {
      final d = s.receive();
      if (d == null) break;
      if (_host?.useBle == false && !_directReady &&
          d.address == _target && d.port == _host?.port) {
        _onPacket(d.data);
      }
    }
  }

  Future<void> _onPacket(Uint8List bytes) async {
    final session = _session;
    final key = _key;
    final host = _host;
    if (key == null || host == null) return;
    final packet = await openPacket(
      bytes,
      key: key,
      expectDeviceId: deviceId,
    );
    if (packet == null) return;
    if (_host?.id != host.id || session != _session || _suspended || _disposed) return;
    if (packet.type == MsgType.mediaStatus) {
      if (packet.payload.length != 9) return;
      final data = ByteData.sublistView(packet.payload);
      final echo = data.getUint32(4);
      if (data.getUint32(0) != session || echo <= _lastMediaReply || echo > _seq) return;
      _lastMediaReply = echo;
      _lastMediaSample = _clock.elapsedMicroseconds;
      _mediaPlaying = switch (data.getUint8(8)) {
        1 => false,
        2 => true,
        _ => null,
      };
      _notify();
      return;
    }
    if (packet.type != MsgType.pong) return;
    final pong = Pong.parse(packet.payload);
    if (pong == null) return;
    final now = _clock.elapsedMicroseconds;
    final sent = _pingSentUs[pong.echoSeq];
    final preview = pong.preview;
    if (preview != null && preview.clientSession != null) {
      // A push repeats the latest ping's echo. Only a fresh ping response
      // can establish a new source. Late updates must never rewind a swap.
      if (preview.clientSession != session) return;
      if (sent == null && (packet.session != _previewHostSession ||
          pong.echoSeq != _previewEcho)) {
        return;
      }
      if (sent != null && sent <= _lastPreviewUs) return;
      if (packet.session == _previewHostSession && packet.seq <= _previewSeq) return;
      _previewHostSession = packet.session;
      _previewSeq = packet.seq;
      _previewEcho = pong.echoSeq;
      if (sent != null) _lastPreviewUs = sent;
      _settlePing?.cancel();
      onPreview?.call(host.id, preview, true);
    }
    if (sent == null) return;
    _lastPongUs = now;
    _pingSentUs.remove(pong.echoSeq);
    if (preview != null && preview.clientSession == null && sent > _lastPreviewUs) {
      _previewEcho = null;
      _lastPreviewUs = sent;
      onPreview?.call(host.id, preview, sent - _lastMoveUs >= 50000);
    }
    final ms = ((now - sent) / 1000).round();
    _latencyMs = ms;
    if (!_latency.isClosed) _latency.add(ms);
    unawaited(_refreshRemoteRoute());
    if (pong.os != host.os) onHostOs?.call(host.id, pong.os);
    if (_state != LinkState.connected) {
      _setState(LinkState.connected);
    } else {
      _notify();
    }
  }

  static Future<InternetAddress?> _resolve(String address) async {
    final literal = InternetAddress.tryParse(address);
    if (literal != null) return literal;
    try {
      final found = await InternetAddress.lookup(address)
          .timeout(const Duration(seconds: 3));
      for (final a in found) {
        if (a.type == InternetAddressType.IPv4) return a;
      }
      return found.isEmpty ? null : found.first;
    } catch (_) {
      return null;
    }
  }

  void _setState(LinkState s) {
    if (_state == s) return;
    _state = s;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _resumeProbe?.cancel();
    _stopPinging();
    _sendBye();
    _closeBle();
    _closeDirect();
    _flushTimer?.cancel();
    _disposed = true;
    _retireSocket();
    _latency.close();
    super.dispose();
  }
}

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../net/control.dart';
import 'scope.dart';

/// The ActivityKit widget links back to the app for a user-initiated reconnect.
class ConnectionActivity with WidgetsBindingObserver {
  ConnectionActivity(this.services);

  final AirWandServices services;
  static const _channel = MethodChannel('app.airwand/connection-activity');
  static final _clock = Stopwatch()..start();
  (LinkState, ControlRoute?, String)? _published;
  int _lastUpdate = -10000;

  void start() {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return;
    WidgetsBinding.instance.addObserver(this);
    services.control.addListener(_update);
    services.settings.addListener(_update);
    final initial = Uri.tryParse(
        WidgetsBinding.instance.platformDispatcher.defaultRouteName);
    if (initial != null) _handle(initial);
  }

  @override
  Future<bool> didPushRouteInformation(
          RouteInformation routeInformation) async =>
      _handle(routeInformation.uri);

  bool _handle(Uri uri) {
    if (uri.scheme != 'stellune' ||
        uri.host != 'connection' ||
        uri.path != '/reconnect') {
      return false;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final active = services.hosts.active;
      if (active != null) unawaited(services.control.reconnect(active));
    });
    WidgetsBinding.instance.ensureVisualUpdate();
    return true;
  }

  void _update() {
    final control = services.control;
    final current = (control.state, control.route, services.settings.language);
    final now = _clock.elapsedMilliseconds;
    if (_published == current && now - _lastUpdate < 8000) return;
    _published = current;
    _lastUpdate = now;
    unawaited(_send(
      control.host == null ? 'end' : 'update',
      {
        'state': control.state.name,
        'route': control.route?.shortLabel ?? '',
        'language': services.settings.language
      },
    ));
  }

  Future<void> _send(String method, Map<String, String> data) async {
    try {
      await _channel.invokeMethod<void>(method, data);
    } on MissingPluginException {
      // Live Activities require a compatible iOS version and build.
    } on PlatformException {
      // The control connection remains available if iOS declines the activity.
    }
  }
}

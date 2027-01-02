import 'dart:typed_data';

import 'package:airwand/net/hosts.dart';
import 'package:airwand/net/protocol.dart';
import 'package:airwand/state/scope.dart';
import 'package:airwand/ui/components/remote_preview.dart';
import 'package:airwand/ui/prism/prism.dart';
import 'package:airwand/ui/screens/trackpad_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('first swipe after an interrupted touch still sends movement',
      (tester) async {
    final services = (await tester.runAsync(() async {
      SharedPreferences.setMockInitialValues({'orbit.deviceId.v1': '0' * 32});
      return AirWandServices.create(await SharedPreferences.getInstance());
    }))!;
    final host = PairedHost(
      id: 'a' * 32,
      name: 'PC',
      os: HostOs.windows,
      address: '',
      port: Proto.port,
      key: Uint8List(32),
      pairedAt: DateTime.now(),
    );
    final model = RemoteModel()..setHost(host);
    final spectral = SpectralController();
    addTearDown(model.dispose);
    addTearDown(spectral.dispose);
    addTearDown(services.control.dispose);

    await tester.pumpWidget(MaterialApp(
      home: AirWandScope(
        services: services,
        child: Scaffold(
          body: TrackpadView(
            host: host,
            hostIndex: 0,
            hostCount: 1,
            spectral: spectral,
            model: model,
            onSwitchHost: (_) {},
          ),
        ),
      ),
    ));
    final pad = find.byType(SpectralField);
    final center = tester.getCenter(pad);
    final interrupted = await tester.startGesture(center);
    await tester.pump();

    // Simulate interruption before a corresponding up or cancel arrives.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final swipe = await tester.startGesture(center + const Offset(0, 20));
    await swipe.moveBy(const Offset(40, 0));
    await tester.pump();
    final packet = model.packetName;
    await swipe.cancel();
    await interrupted.cancel();
    await tester.pumpWidget(const SizedBox.shrink());
    expect(packet, 'MOVE');
  });
}

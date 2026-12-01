import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ugouser/otpverification/otpverification_widget.dart';

void main() {
  for (final width in [360.0, 320.0, 240.0]) {
    testWidgets('OTP fields fit at ${width.toInt()} logical pixels',
        (tester) async {
      tester.view.physicalSize = Size(width, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        const MaterialApp(
          home: OtpverificationWidget(mobile: 9550614440),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
    });
  }
}

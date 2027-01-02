// Material theme that forwards to the Prism design system.
import 'package:flutter/material.dart';
import 'package:flutter/cupertino.dart' show CupertinoPageTransitionsBuilder;
import 'package:flutter/services.dart';

import 'prism/prism.dart';

export 'prism/prism.dart';

class PrismTheme {
  PrismTheme._();

  static ThemeData dark() {
    final scheme = ColorScheme.fromSeed(
      seedColor: P.spectrumMac[0],
      brightness: Brightness.dark,
    ).copyWith(
      surface: P.bg,
      onSurface: P.text,
      primary: P.spectrumMac[0],
      secondary: P.spectrumMac[2],
      error: P.bad,
      outline: P.hair,
    );
    final base = ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: scheme,
      scaffoldBackgroundColor: P.bg,
      canvasColor: P.bg,
      splashFactory: NoSplash.splashFactory,
      highlightColor: Colors.transparent,
      dividerColor: P.hair,
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: <TargetPlatform, PageTransitionsBuilder>{
          TargetPlatform.android: CupertinoPageTransitionsBuilder(),
          TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
        },
      ),
    );
    final body = PT.body.copyWith(color: P.text);
    return base.copyWith(
      textTheme: base.textTheme.copyWith(
        displayLarge: PT.display(40).copyWith(color: P.text),
        titleLarge: PT.title.copyWith(color: P.text),
        bodyLarge: body,
        bodyMedium: body,
        bodySmall: body.copyWith(fontSize: 13, color: P.text2),
        labelLarge: PT.label.copyWith(color: P.text),
        labelSmall: PT.cap.copyWith(color: P.text2),
      ),
      iconTheme: const IconThemeData(color: P.text, size: 20),
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: Colors.transparent,
        modalBackgroundColor: Colors.transparent,
        elevation: 0,
      ),
      textSelectionTheme: TextSelectionThemeData(
        cursorColor: P.spectrumMac[3],
        selectionColor: alpha(P.spectrumMac[0], 0.35),
        selectionHandleColor: P.spectrumMac[3],
      ),
    );
  }

  static const overlay = SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        systemNavigationBarColor: Colors.transparent,
        systemNavigationBarDividerColor: Colors.transparent,
        statusBarIconBrightness: Brightness.light,
        statusBarBrightness: Brightness.dark,
        systemNavigationBarIconBrightness: Brightness.light,
      );
}

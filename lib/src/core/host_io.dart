import 'dart:io';

/// Whether this runs on Android.
bool get hostIsAndroid => Platform.isAndroid;

/// Whether this runs on iOS or macOS.
bool get hostIsApple => Platform.isIOS || Platform.isMacOS;

/// Whether this runs on Windows.
bool get hostIsWindows => Platform.isWindows;

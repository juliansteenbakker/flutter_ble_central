import 'package:flutter_ble_central/src/core/ble_central_platform.dart';
import 'package:flutter_ble_central/src/web/flutter_ble_central_web_platform.dart';
import 'package:flutter_web_plugins/flutter_web_plugins.dart';

/// Registers the web implementation.
class FlutterBleCentralWeb {
  /// Makes Web Bluetooth the platform in use.
  static void registerWith(Registrar registrar) {
    BleCentralPlatform.instance = BleCentralWebPlatform();
  }
}

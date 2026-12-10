import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// What `FlutterBleCentral` talks to.
///
/// The native platforms answer over method and event channels. Platforms
/// implemented in Dart replace [instance] with an object that answers the
/// same method names, with the same arguments and results, and publishes the
/// same events. Methods a platform cannot serve throw a [PlatformException]
/// with code `unsupported`, as the native ones do.
abstract class BleCentralPlatform {
  /// The platform in use; the method channels unless a Dart implementation
  /// registered itself.
  static BleCentralPlatform instance = MethodChannelBleCentral();

  /// Runs [method] with [arguments], as `MethodChannel.invokeMethod` would.
  @optionalTypeArgs
  Future<T?> invokeMethod<T>(String method, [Object? arguments]);

  /// The events of the channel named `dev.steenbakker.flutter_ble_central/`
  /// followed by [name], such as `scan_result`.
  Stream<Object?> events(String name);
}

/// The [BleCentralPlatform] of the native platforms.
class MethodChannelBleCentral extends BleCentralPlatform {
  static const _prefix = 'dev.steenbakker.flutter_ble_central/';
  static const _methods = MethodChannel('${_prefix}method');

  @override
  @optionalTypeArgs
  Future<T?> invokeMethod<T>(String method, [Object? arguments]) =>
      _methods.invokeMethod<T>(method, arguments);

  @override
  Stream<Object?> events(String name) =>
      EventChannel('$_prefix$name').receiveBroadcastStream();
}

// The host platform, without importing dart:io on the web.
export 'host_io.dart' if (dart.library.js_interop) 'host_web.dart';

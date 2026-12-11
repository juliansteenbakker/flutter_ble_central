/// The Web Bluetooth API, which `package:web` does not bind yet.
@JS()
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:web/web.dart';

/// `navigator.bluetooth`, or null where the browser has no Web Bluetooth.
@JS('navigator.bluetooth')
external Bluetooth? get navigatorBluetooth;

/// The `Bluetooth` interface.
extension type Bluetooth._(JSObject _) implements EventTarget {
  /// Whether the device has a Bluetooth adapter the browser can use.
  external JSPromise<JSBoolean> getAvailability();

  /// Whether the browser has [getDevices].
  bool get hasGetDevices => has('getDevices');

  /// The devices this origin was given before, also in earlier sessions.
  external JSPromise<JSArray<BluetoothDevice>> getDevices();

  /// Shows the browser's device picker; needs a user gesture.
  external JSPromise<BluetoothDevice> requestDevice(
    RequestDeviceOptions options,
  );
}

/// Options for [Bluetooth.requestDevice].
extension type RequestDeviceOptions._(JSObject _) implements JSObject {
  /// Creates options listing the devices that match any of [filters], or
  /// every device with [acceptAllDevices].
  external factory RequestDeviceOptions({
    JSArray<BluetoothLEScanFilter>? filters,
    JSArray<JSString>? optionalServices,
    bool? acceptAllDevices,
  });
}

/// A filter for [RequestDeviceOptions].
extension type BluetoothLEScanFilter._(JSObject _) implements JSObject {
  /// Creates a filter on advertised [services], or a [name] or [namePrefix].
  external factory BluetoothLEScanFilter({
    JSArray<JSString>? services,
    String? name,
    String? namePrefix,
  });
}

/// The `BluetoothDevice` interface.
extension type BluetoothDevice._(JSObject _) implements EventTarget {
  /// An opaque id, stable for this origin.
  external String get id;

  /// The advertised name.
  external String? get name;

  /// The GATT server.
  external BluetoothRemoteGATTServer? get gatt;

  /// Whether the browser has [watchAdvertisements].
  bool get hasWatchAdvertisements => has('watchAdvertisements');

  /// Fires `advertisementreceived` for each advertisement until aborted.
  external JSPromise<JSAny?> watchAdvertisements([
    WatchAdvertisementsOptions options,
  ]);
}

/// Options for [BluetoothDevice.watchAdvertisements].
extension type WatchAdvertisementsOptions._(JSObject _) implements JSObject {
  /// Creates options that stop watching once [signal] aborts.
  external factory WatchAdvertisementsOptions({AbortSignal? signal});
}

/// The `BluetoothRemoteGATTServer` interface.
extension type BluetoothRemoteGATTServer._(JSObject _) implements JSObject {
  /// Whether the link is up.
  external bool get connected;

  /// Connects.
  external JSPromise<BluetoothRemoteGATTServer> connect();

  /// Disconnects.
  external void disconnect();

  /// The primary services this origin may access.
  external JSPromise<JSArray<BluetoothRemoteGATTService>> getPrimaryServices();
}

/// The `BluetoothRemoteGATTService` interface.
extension type BluetoothRemoteGATTService._(JSObject _) implements JSObject {
  /// The 128-bit UUID, lowercase.
  external String get uuid;

  /// Whether this is a primary service.
  external bool get isPrimary;

  /// The characteristics of this service.
  external JSPromise<JSArray<BluetoothRemoteGATTCharacteristic>>
      getCharacteristics();
}

/// The `BluetoothCharacteristicProperties` interface.
extension type BluetoothCharacteristicProperties._(JSObject _)
    implements JSObject {
  /// Whether the value can be broadcast.
  external bool get broadcast;

  /// Whether the value can be read.
  external bool get read;

  /// Whether commands can be written.
  external bool get writeWithoutResponse;

  /// Whether requests can be written.
  external bool get write;

  /// Whether the device can notify.
  external bool get notify;

  /// Whether the device can indicate.
  external bool get indicate;

  /// Whether signed writes are supported.
  external bool get authenticatedSignedWrites;

  /// Whether reliable writes are supported.
  external bool get reliableWrite;

  /// Whether the descriptors can be written.
  external bool get writableAuxiliaries;
}

/// The `BluetoothRemoteGATTCharacteristic` interface.
extension type BluetoothRemoteGATTCharacteristic._(JSObject _)
    implements EventTarget {
  /// The 128-bit UUID, lowercase.
  external String get uuid;

  /// What the characteristic supports.
  external BluetoothCharacteristicProperties get properties;

  /// The last value read or notified.
  external JSDataView? get value;

  /// Reads the value.
  external JSPromise<JSDataView> readValue();

  /// Writes a request, which the device acknowledges.
  external JSPromise<JSAny?> writeValueWithResponse(JSUint8Array value);

  /// Writes a command, which the device does not acknowledge.
  external JSPromise<JSAny?> writeValueWithoutResponse(JSUint8Array value);

  /// Enables notifications or indications.
  external JSPromise<BluetoothRemoteGATTCharacteristic> startNotifications();

  /// Disables notifications or indications.
  external JSPromise<BluetoothRemoteGATTCharacteristic> stopNotifications();

  /// The descriptors this origin may access.
  external JSPromise<JSArray<BluetoothRemoteGATTDescriptor>> getDescriptors();
}

/// The `BluetoothRemoteGATTDescriptor` interface.
extension type BluetoothRemoteGATTDescriptor._(JSObject _) implements JSObject {
  /// The 128-bit UUID, lowercase.
  external String get uuid;

  /// Reads the value.
  external JSPromise<JSDataView> readValue();

  /// Writes the value.
  external JSPromise<JSAny?> writeValue(JSUint8Array value);
}

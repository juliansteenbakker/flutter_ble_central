import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:flutter_ble_central/src/web/web_bluetooth.dart';
import 'package:web/web.dart' show AbortSignal, DOMException, Event;

/// The service of the fake peripheral.
const echoService = '0000ffe0-0000-1000-8000-00805f9b34fb';

/// Answers each write with two notifications: the value, then the value with
/// every byte incremented.
const echoCharacteristic = '0000ffe1-0000-1000-8000-00805f9b34fb';

/// The user description of [echoCharacteristic].
const echoDescriptor = '00002901-0000-1000-8000-00805f9b34fb';

/// A `navigator.bluetooth` with one peripheral, so the platform's JS interop
/// runs as it does in a browser.
class FakeWebBluetooth {
  /// Whether the picker returns the peripheral; false closes it.
  bool picks = true;

  /// The options of the last picker.
  JSObject? lastOptions;

  bool _hasAdapter = true;
  final _Listeners _listeners = _Listeners();

  /// Whether the browser has a Bluetooth adapter; setting it tells the page,
  /// as plugging in or removing a dongle does.
  bool get hasAdapter => _hasAdapter;

  set hasAdapter(bool value) {
    _hasAdapter = value;
    _listeners.dispatch('availabilitychanged');
  }

  late final FakeDevice device = FakeDevice._();

  /// The JS object to pass as `bluetooth`.
  late final Bluetooth js =
      createJSInteropWrapper(_Bluetooth(this)) as Bluetooth;
}

@JSExport()
class _Bluetooth {
  _Bluetooth(this._fake);

  final FakeWebBluetooth _fake;

  JSPromise<JSBoolean> getAvailability() =>
      Future.value(_fake._hasAdapter.toJS).toJS;

  void addEventListener(String type, JSFunction listener) =>
      _fake._listeners.add(type, listener);

  void removeEventListener(String type, JSFunction listener) =>
      _fake._listeners.remove(type, listener);

  /// Like Chrome, hands the device back unseen, so it has to advertise
  /// before it connects.
  JSPromise<JSArray<JSObject>> getDevices() {
    _fake.device._seen = false;
    return Future.value([_fake.device.js].toJS).toJS;
  }

  JSPromise<JSObject> requestDevice(JSObject options) {
    _fake.lastOptions = options;
    if (!_fake._hasAdapter) {
      return _reject(
        DOMException('Bluetooth adapter not available.', 'NotFoundError'),
      );
    }
    if (!_fake.picks) {
      return _reject(
        DOMException(
          'User cancelled the requestDevice() chooser.',
          'NotFoundError',
        ),
      );
    }
    _fake.device._seen = true;
    return Future.value(_fake.device.js).toJS;
  }
}

class _Listeners {
  final Map<String, List<JSFunction>> _byType = {};

  void add(String type, JSFunction listener) =>
      (_byType[type] ??= []).add(listener);

  void remove(String type, JSFunction listener) =>
      _byType[type]?.remove(listener);

  void dispatch(String type) {
    for (final listener in [...?_byType[type]]) {
      listener.callAsFunction(null, JSObject());
    }
  }
}

/// The fake peripheral.
@JSExport()
class FakeDevice {
  FakeDevice._();

  final _Listeners _listeners = _Listeners();
  bool _connected = false;
  bool _seen = true;

  /// Whether the device advertises while it is watched.
  bool advertises = true;

  /// Whether the page is watching its advertisements.
  bool watching = false;

  /// How long after watching starts the device advertises.
  Duration advertisementDelay = Duration.zero;

  bool _busy = false;

  /// Whether listing the characteristics fails.
  bool failsDiscovery = false;

  /// Whether connecting succeeds; false leaves it pending for ever.
  bool connects = true;

  late final JSObject js = createJSInteropWrapper(this);
  late final JSObject _server = createJSInteropWrapper(_Server(this));
  late final _Characteristic _echo = _Characteristic(this);

  String get id => 'device-1';

  String? get name => 'Echo';

  JSObject get gatt => _server;

  void addEventListener(String type, JSFunction listener) =>
      _listeners.add(type, listener);

  void removeEventListener(String type, JSFunction listener) =>
      _listeners.remove(type, listener);

  JSPromise<JSAny?> watchAdvertisements([JSObject? options]) {
    watching = true;
    options?.getProperty<AbortSignal?>('signal'.toJS)?.addEventListener(
          'abort',
          ((Event _) {
            watching = false;
          }).toJS,
        );
    if (advertises) {
      Timer(advertisementDelay, () {
        if (!watching) return;
        _seen = true;
        _listeners.dispatch('advertisementreceived');
      });
    }
    return Future<JSAny?>.value().toJS;
  }

  /// Completes with [value] a moment later, or rejects at once when another
  /// operation is still running, as browsers do.
  JSPromise<T> _operation<T extends JSAny?>(T Function() value) {
    if (_busy) {
      return _reject(
        DOMException('GATT operation already in progress.', 'NetworkError'),
      ) as JSPromise<T>;
    }
    _busy = true;
    return Future<T>.delayed(const Duration(milliseconds: 5), () {
      _busy = false;
      return value();
    }).toJS;
  }

  /// Drops the link, as if the peripheral went away.
  void dropLink() {
    _connected = false;
    _listeners.dispatch('gattserverdisconnected');
  }
}

@JSExport()
class _Server {
  _Server(this._device);

  final FakeDevice _device;

  bool get connected => _device._connected;

  JSFunction? _abort;

  JSPromise<JSObject> connect() {
    if (!_device._seen) {
      return _reject(
        DOMException(
          'Bluetooth Device is no longer in range.',
          'NetworkError',
        ),
      );
    }
    if (!_device.connects) {
      return JSPromise<JSObject>(
        (JSFunction resolve, JSFunction reject) {
          _abort = reject;
        }.toJS,
      );
    }
    _device._connected = true;
    return Future.value(_device._server).toJS;
  }

  /// Like Chrome, aborts a pending connect and only reports a link that was
  /// up.
  void disconnect() {
    _abort?.callAsFunction(
      null,
      DOMException('Connection attempt aborted.', 'AbortError'),
    );
    _abort = null;
    if (_device._connected) _device.dropLink();
  }

  JSPromise<JSArray<JSObject>> getPrimaryServices() =>
      Future.value([createJSInteropWrapper(_Service(_device))].toJS).toJS;
}

@JSExport()
class _Service {
  _Service(this._device);

  final FakeDevice _device;

  String get uuid => echoService;

  bool get isPrimary => true;

  JSPromise<JSArray<JSObject>> getCharacteristics() {
    if (_device.failsDiscovery) {
      return _reject(DOMException('GATT operation failed.', 'NetworkError'));
    }
    return Future.value([_device._echo.js].toJS).toJS;
  }
}

@JSExport()
class _Properties {
  bool get broadcast => false;
  bool get read => true;
  bool get writeWithoutResponse => true;
  bool get write => true;
  bool get notify => true;
  bool get indicate => false;
  bool get authenticatedSignedWrites => false;
  bool get reliableWrite => false;
  bool get writableAuxiliaries => false;
}

@JSExport()
class _Characteristic {
  _Characteristic(this._device);

  final FakeDevice _device;
  final _Listeners _listeners = _Listeners();
  Uint8List _value = Uint8List.fromList([0]);
  bool _notifying = false;

  late final JSObject js = createJSInteropWrapper(this);
  late final JSObject _descriptor =
      createJSInteropWrapper(_Descriptor(_device));

  String get uuid => echoCharacteristic;

  JSObject get properties => createJSInteropWrapper(_Properties());

  JSDataView get value => ByteData.sublistView(_value).toJS;

  JSPromise<JSDataView> readValue() => _device._operation(() => value);

  JSPromise<JSAny?> writeValueWithResponse(JSUint8Array value) =>
      _write(value.toDart);

  JSPromise<JSAny?> writeValueWithoutResponse(JSUint8Array value) =>
      _write(value.toDart);

  JSPromise<JSAny?> _write(Uint8List value) => _device._operation(() {
        _value = Uint8List.fromList(value);
        if (_notifying) {
          // Two in a row, reusing one buffer the way browsers do.
          _listeners.dispatch('characteristicvaluechanged');
          for (var i = 0; i < _value.length; i++) {
            _value[i] = (_value[i] + 1) & 0xFF;
          }
          _listeners.dispatch('characteristicvaluechanged');
        }
        return null;
      });

  JSPromise<JSObject> startNotifications() => _device._operation(() {
        _notifying = true;
        return js;
      });

  JSPromise<JSObject> stopNotifications() => _device._operation(() {
        _notifying = false;
        return js;
      });

  JSPromise<JSArray<JSObject>> getDescriptors() =>
      Future.value([_descriptor].toJS).toJS;

  void addEventListener(String type, JSFunction listener) =>
      _listeners.add(type, listener);

  void removeEventListener(String type, JSFunction listener) =>
      _listeners.remove(type, listener);
}

@JSExport()
class _Descriptor {
  _Descriptor(this._device);

  final FakeDevice _device;

  String get uuid => echoDescriptor;

  JSPromise<JSDataView> readValue() => _device._operation(
        () => ByteData.sublistView(Uint8List.fromList('Echo'.codeUnits)).toJS,
      );

  JSPromise<JSAny?> writeValue(JSUint8Array value) =>
      _device._operation(() => null);
}

@JS('Promise.reject')
external JSPromise<T> _reject<T extends JSAny?>(JSAny reason);

/// The value of [property] of [object], for checking picker options.
T? optionOf<T extends JSAny?>(JSObject object, String property) =>
    object.getProperty<T>(property.toJS);

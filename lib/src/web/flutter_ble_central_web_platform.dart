import 'dart:async';
import 'dart:js_interop';

import 'package:flutter/services.dart';
import 'package:flutter_ble_central/src/core/ble_central_platform.dart';
import 'package:flutter_ble_central/src/web/web_bluetooth.dart';
import 'package:web/web.dart' show AbortController, DOMException, Event;

// Values of the Dart enums that cross the channel.
const _stateUnsupported = 1;
const _stateIdle = 4;
const _permissionGranted = 0;
const _permissionUnsupported = 6;
const _gattDisconnected = 0;
const _gattConnecting = 1;
const _gattConnected = 2;

/// The web implementation, over Web Bluetooth.
///
/// Pages cannot scan: the user picks each device in the browser's picker,
/// through `requestDevice`, and the device's id is its address from then on.
/// Only the services named when it was picked are reachable.
class BleCentralWebPlatform extends BleCentralPlatform {
  /// Creates the implementation on [bluetooth], `navigator.bluetooth` by
  /// default.
  BleCentralWebPlatform({Bluetooth? bluetooth})
      : _bluetooth = bluetooth ?? navigatorBluetooth {
    // A new listener is told the state; later changes follow as they happen.
    _controller('ble_state_changed').onListen = _publishState;
    _bluetooth?.addEventListener(
      'availabilitychanged',
      ((Event _) => _publishState()).toJS,
    );
  }

  final Bluetooth? _bluetooth;
  final Map<String, StreamController<Object?>> _events = {};
  final Map<String, _Device> _devices = {};

  @override
  Stream<Object?> events(String name) => _controller(name).stream;

  StreamController<Object?> _controller(String name) =>
      _events.putIfAbsent(name, StreamController<Object?>.broadcast);

  void _publish(String name, Object? event) {
    final controller = _events[name];
    if (controller != null && controller.hasListener) controller.add(event);
  }

  @override
  Future<T?> invokeMethod<T>(String method, [Object? arguments]) async {
    final args = arguments is Map ? arguments : const <Object?, Object?>{};
    _Device device() => _device(args['address']! as String);
    Future<R> gatt<R>(Future<R> Function(_Device device) operation) {
      final target = device();
      return target._queued(() => operation(target));
    }

    final Object? result;
    switch (method) {
      case 'isSupported':
        result = _bluetooth != null;
      case 'isBluetoothOn':
        result = await _available();
      case 'requestPermission' || 'hasPermission':
        // The browser asks for each device when it is picked.
        result =
            _bluetooth != null ? _permissionGranted : _permissionUnsupported;
      case 'requestDevice':
        result = await _requestDevice(args);
      case 'connect':
        await (await _remembered(args['address']! as String))
            .connect(timeout: args['timeout'] as int? ?? 15);
        result = null;
      case 'disconnect':
        device().disconnect();
        result = null;
      case 'getConnectionState':
        result = _devices[args['address']]?.connected ?? false
            ? _gattConnected
            : _gattDisconnected;
      case 'discoverServices':
        result = await gatt((device) => device.discover());
      case 'readCharacteristic':
        result = await gatt((device) => device.readCharacteristic(_key(args)));
      case 'writeCharacteristic':
        await gatt(
          (device) => device.writeCharacteristic(
            _key(args),
            args['value']! as Uint8List,
            withoutResponse: args['withoutResponse'] as bool? ?? false,
          ),
        );
        result = null;
      case 'setCharacteristicNotification':
        await gatt(
          (device) => device.setNotification(
            _key(args),
            enable: args['enable']! as bool,
          ),
        );
        result = null;
      case 'readDescriptor':
        result = await gatt((device) => device.readDescriptor(_key(args)));
      case 'writeDescriptor':
        await gatt(
          (device) => device.writeDescriptor(
            _key(args),
            args['value']! as Uint8List,
          ),
        );
        result = null;
      case 'requestMtu':
        // Web Bluetooth does not tell; the minimum is always safe.
        result = 23;
      default:
        throw PlatformException(
          code: 'unsupported',
          message: '$method is not supported on the web',
        );
    }
    return result as T?;
  }

  Bluetooth get _api =>
      _bluetooth ??
      (throw PlatformException(
        code: 'unsupported',
        message: 'This browser has no Web Bluetooth',
      ));

  Future<bool> _available() async {
    final bluetooth = _bluetooth;
    if (bluetooth == null) return false;
    try {
      return (await bluetooth.getAvailability().toDart).toDart;
    } on Object {
      return false;
    }
  }

  _Device _device(String address) =>
      _devices[address] ??
      (throw PlatformException(
        code: 'CONNECTION_ERROR',
        message: 'Unknown device $address; get it from requestDevice',
      ));

  /// The device at [address], also when it was picked before this page
  /// loaded and the browser lets the page have it back.
  Future<_Device> _remembered(String address) async {
    final bluetooth = _bluetooth;
    if (!_devices.containsKey(address) &&
        bluetooth != null &&
        bluetooth.hasGetDevices) {
      try {
        for (final known in (await bluetooth.getDevices().toDart).toDart) {
          if (known.id == address) {
            _devices[address] ??= _Device(this, known, unseen: true);
          }
        }
      } on Object {
        // Falls through to the unknown device error.
      }
    }
    return _device(address);
  }

  Future<Map<String, Object?>?> _requestDevice(
    Map<Object?, Object?> args,
  ) async {
    final services = [
      for (final uuid in args['services'] as List<Object?>? ?? const [])
        normalizeUuid(uuid! as String),
    ];
    final optional = [
      for (final uuid in args['optionalServices'] as List<Object?>? ?? const [])
        normalizeUuid(uuid! as String),
    ];
    final namePrefix = args['namePrefix'] as String?;
    final acceptAll = args['acceptAllDevices'] as bool? ?? false;
    final usable = {...services, ...optional}.map((s) => s.toJS).toList().toJS;
    // A device matches when it passes any one filter, but all of a filter.
    final options = acceptAll
        ? RequestDeviceOptions(acceptAllDevices: true, optionalServices: usable)
        : RequestDeviceOptions(
            filters: [
              for (final service in services)
                BluetoothLEScanFilter(services: [service.toJS].toJS),
              if (namePrefix != null)
                BluetoothLEScanFilter(namePrefix: namePrefix),
            ].toJS,
            optionalServices: usable,
          );

    final BluetoothDevice picked;
    try {
      picked = await _api.requestDevice(options).toDart;
    } on Object catch (e) {
      // NotFoundError: the user closed the picker without choosing, or the
      // browser has no Bluetooth adapter to show it for.
      if (_isNotFound(e) && !_mentionsAdapter(e) && await _available()) {
        return null;
      }
      throw PlatformException(code: 'REQUEST_DEVICE_ERROR', message: '$e');
    }
    final device = _devices[picked.id] ??= _Device(this, picked);
    return {'address': device.address, 'name': picked.name};
  }

  ({String service, String characteristic, String? descriptor}) _key(
    Map<Object?, Object?> args,
  ) =>
      (
        service: normalizeUuid(args['serviceUuid']! as String),
        characteristic: normalizeUuid(args['characteristicUuid']! as String),
        descriptor: switch (args['descriptorUuid']) {
          final String uuid => normalizeUuid(uuid),
          _ => null,
        },
      );

  void _publishState() {
    unawaited(
      _available().then(
        (on) => _publish(
          'ble_state_changed',
          // The browser reports whether there is an adapter, not whether it
          // is powered on.
          on ? _stateIdle : _stateUnsupported,
        ),
      ),
    );
  }
}

typedef _Key = ({String service, String characteristic, String? descriptor});

class _Device {
  _Device(this._owner, this._device, {bool unseen = false}) : _unseen = unseen {
    _device.addEventListener(
      'gattserverdisconnected',
      ((Event _) {
        _clear();
        _owner._publish(
          'connection_state',
          {'address': address, 'state': _gattDisconnected},
        );
      }).toJS,
    );
  }

  final BleCentralWebPlatform _owner;
  final BluetoothDevice _device;
  final Map<_Key, BluetoothRemoteGATTCharacteristic> _characteristics = {};
  final Map<_Key, BluetoothRemoteGATTDescriptor> _descriptors = {};
  final Map<_Key, JSFunction> _listeners = {};
  Future<void> _pending = Future.value();

  /// Whether the browser may not have seen the device advertise this session,
  /// as with one from `getDevices`; it refuses to connect to it until it has.
  bool _unseen;

  String get address => _device.id;

  bool get connected => _device.gatt?.connected ?? false;

  BluetoothRemoteGATTServer get _server =>
      _device.gatt ??
      (throw PlatformException(
        code: 'CONNECTION_ERROR',
        message: 'The device has no GATT server',
      ));

  void _state(int state) => _owner._publish(
        'connection_state',
        {'address': address, 'state': state},
      );

  /// Connects; a device not seen yet is first waited for to advertise.
  /// Both share one deadline of [timeout] seconds, unless it is 0.
  Future<void> connect({required int timeout}) async {
    if (connected) {
      _state(_gattConnected);
      return;
    }
    _state(_gattConnecting);
    final elapsed = Stopwatch()..start();
    Duration? left() =>
        timeout > 0 ? Duration(seconds: timeout) - elapsed.elapsed : null;
    try {
      if (_unseen) await _advertisement(left());
      final connecting = _server.connect().toDart;
      final limit = left();
      await (limit != null ? connecting.timeout(limit) : connecting);
    } on TimeoutException {
      disconnect();
      _state(_gattDisconnected);
      throw PlatformException(
        code: 'CONNECTION_ERROR',
        message: 'Connection timeout',
      );
    } on Object catch (e) {
      _state(_gattDisconnected);
      throw PlatformException(code: 'CONNECTION_ERROR', message: '$e');
    }
    _unseen = false;
    _state(_gattConnected);
  }

  /// Watches advertisements until one arrives, so the browser has seen the
  /// device, for at most [limit]; skipped where the browser cannot watch them.
  Future<void> _advertisement(Duration? limit) async {
    if (!_device.hasWatchAdvertisements) return;
    final seen = Completer<void>();
    final listener = ((Event _) {
      if (!seen.isCompleted) seen.complete();
    }).toJS;
    final watching = AbortController();
    _device.addEventListener('advertisementreceived', listener);
    try {
      final received = () async {
        await _device
            .watchAdvertisements(
              WatchAdvertisementsOptions(signal: watching.signal),
            )
            .toDart;
        await seen.future;
      }();
      await (limit != null ? received.timeout(limit) : received);
    } finally {
      watching.abort();
      _device.removeEventListener('advertisementreceived', listener);
    }
  }

  void disconnect() => _device.gatt?.disconnect();

  /// Runs [operation] once the ones before it are done; the browser rejects a
  /// GATT operation while another is in progress.
  Future<T> _queued<T>(Future<T> Function() operation) {
    final result = _pending.then((_) => operation());
    _pending = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  void _clear() {
    for (final MapEntry(:key, value: listener) in _listeners.entries) {
      _characteristics[key]
          ?.removeEventListener('characteristicvaluechanged', listener);
    }
    _listeners.clear();
    _characteristics.clear();
    _descriptors.clear();
  }

  Future<List<Object?>> discover() async {
    final List<BluetoothRemoteGATTService> services;
    try {
      services = (await _server.getPrimaryServices().toDart).toDart;
    } on Object catch (e) {
      // NotFoundError: none of the services this page may use is there.
      if (_isNotFound(e)) return [];
      throw PlatformException(
        code: 'SERVICE_DISCOVERY_ERROR',
        message: '$e',
      );
    }
    // Collected apart, so a failure leaves the previous discovery in place.
    final found = <_Key, BluetoothRemoteGATTCharacteristic>{};
    final foundDescriptors = <_Key, BluetoothRemoteGATTDescriptor>{};
    final result = <Object?>[];
    for (final service in services) {
      final characteristics = <Object?>[];
      for (final characteristic in await _all(service.getCharacteristics())) {
        final key = (
          service: service.uuid,
          characteristic: characteristic.uuid,
          descriptor: null,
        );
        found.putIfAbsent(key, () => characteristic);
        final descriptors = <Object?>[];
        for (final descriptor in await _all(characteristic.getDescriptors())) {
          foundDescriptors.putIfAbsent(
            (
              service: service.uuid,
              characteristic: characteristic.uuid,
              descriptor: descriptor.uuid,
            ),
            () => descriptor,
          );
          descriptors.add({
            'uuid': descriptor.uuid,
            'characteristicUuid': characteristic.uuid,
            'serviceUuid': service.uuid,
          });
        }
        final p = characteristic.properties;
        characteristics.add({
          'uuid': characteristic.uuid,
          'serviceUuid': service.uuid,
          'properties': {
            'broadcast': p.broadcast,
            'read': p.read,
            'writeWithoutResponse': p.writeWithoutResponse,
            'write': p.write,
            'notify': p.notify,
            'indicate': p.indicate,
            'authenticatedSignedWrites': p.authenticatedSignedWrites,
            'extendedProperties': p.reliableWrite || p.writableAuxiliaries,
          },
          'descriptors': descriptors,
        });
      }
      result.add({
        'uuid': service.uuid,
        'isPrimary': service.isPrimary,
        'characteristics': characteristics,
      });
    }
    // Notifications stay started, so their listeners move to the new objects.
    final listening = Map.of(_listeners);
    _clear();
    _characteristics.addAll(found);
    _descriptors.addAll(foundDescriptors);
    for (final MapEntry(:key, value: listener) in listening.entries) {
      final characteristic = _characteristics[key];
      if (characteristic == null) continue;
      characteristic.addEventListener('characteristicvaluechanged', listener);
      _listeners[key] = listener;
    }
    return result;
  }

  /// The items of [promise], or none when the browser reports there are
  /// none, which it does by rejecting.
  static Future<List<T>> _all<T extends JSAny?>(
    JSPromise<JSArray<T>> promise,
  ) async {
    try {
      return (await promise.toDart).toDart;
    } on Object catch (e) {
      if (_isNotFound(e)) return [];
      rethrow;
    }
  }

  /// The characteristic of [key], or a [PlatformException] with [code], the
  /// one of the operation, when it was not discovered.
  BluetoothRemoteGATTCharacteristic _characteristic(_Key key, String code) =>
      _characteristics[(
        service: key.service,
        characteristic: key.characteristic,
        descriptor: null,
      )] ??
      (throw PlatformException(
        code: code,
        message: '${key.characteristic} was not discovered; call '
            'discoverServices first',
      ));

  Future<Uint8List> readCharacteristic(_Key key) async {
    try {
      final characteristic = _characteristic(key, 'READ_ERROR');
      return _bytes(await characteristic.readValue().toDart);
    } on PlatformException {
      rethrow;
    } on Object catch (e) {
      throw PlatformException(code: 'READ_ERROR', message: '$e');
    }
  }

  Future<void> writeCharacteristic(
    _Key key,
    Uint8List value, {
    required bool withoutResponse,
  }) async {
    final characteristic = _characteristic(key, 'WRITE_ERROR');
    try {
      await (withoutResponse
              ? characteristic.writeValueWithoutResponse(value.toJS)
              : characteristic.writeValueWithResponse(value.toJS))
          .toDart;
    } on Object catch (e) {
      throw PlatformException(code: 'WRITE_ERROR', message: '$e');
    }
  }

  Future<void> setNotification(_Key key, {required bool enable}) async {
    final characteristic = _characteristic(key, 'NOTIFICATION_ERROR');
    final plain = (
      service: key.service,
      characteristic: key.characteristic,
      descriptor: null,
    );
    try {
      if (!enable) {
        final listener = _listeners.remove(plain);
        if (listener != null) {
          characteristic.removeEventListener(
            'characteristicvaluechanged',
            listener,
          );
        }
        await characteristic.stopNotifications().toDart;
        return;
      }
      if (!_listeners.containsKey(plain)) {
        final listener = ((Event _) {
          final value = _characteristics[plain]?.value;
          if (value == null) return;
          _owner._publish('characteristic_value', {
            'address': address,
            'serviceUuid': key.service,
            'characteristicUuid': key.characteristic,
            'value': _bytes(value),
          });
        }).toJS;
        _listeners[plain] = listener;
        characteristic.addEventListener('characteristicvaluechanged', listener);
      }
      await characteristic.startNotifications().toDart;
    } on Object catch (e) {
      throw PlatformException(code: 'NOTIFICATION_ERROR', message: '$e');
    }
  }

  BluetoothRemoteGATTDescriptor _descriptor(_Key key, String code) =>
      _descriptors[key] ??
      (throw PlatformException(
        code: code,
        message: '${key.descriptor} was not discovered; call '
            'discoverServices first',
      ));

  Future<Uint8List> readDescriptor(_Key key) async {
    try {
      return _bytes(
        await _descriptor(key, 'READ_DESCRIPTOR_ERROR').readValue().toDart,
      );
    } on PlatformException {
      rethrow;
    } on Object catch (e) {
      throw PlatformException(code: 'READ_DESCRIPTOR_ERROR', message: '$e');
    }
  }

  Future<void> writeDescriptor(_Key key, Uint8List value) async {
    try {
      await _descriptor(key, 'WRITE_DESCRIPTOR_ERROR')
          .writeValue(value.toJS)
          .toDart;
    } on PlatformException {
      rethrow;
    } on Object catch (e) {
      throw PlatformException(code: 'WRITE_DESCRIPTOR_ERROR', message: '$e');
    }
  }

  /// A copy of [view]; the browser reuses the buffer behind a notification.
  static Uint8List _bytes(JSDataView view) {
    final data = view.toDart;
    return Uint8List.fromList(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    );
  }
}

/// [uuid] in its lowercase 128-bit form, which Web Bluetooth accepts.
String normalizeUuid(String uuid) {
  final value = uuid.trim().toLowerCase();
  return switch (value.length) {
    4 => '0000$value-0000-1000-8000-00805f9b34fb',
    8 => '$value-0000-1000-8000-00805f9b34fb',
    _ => value,
  };
}

/// Whether [error] is the `NotFoundError` the browser rejects with when the
/// picker is closed or nothing matches.
bool _isNotFound(Object error) {
  final value = error as JSAny?;
  return value.isA<DOMException>() &&
      (value! as DOMException).name == 'NotFoundError';
}

/// Whether [error] blames the Bluetooth adapter, as Chrome's "Bluetooth
/// adapter not available." does.
bool _mentionsAdapter(Object error) {
  final value = error as JSAny?;
  return value.isA<DOMException>() &&
      (value! as DOMException).message.toLowerCase().contains('adapter');
}

import 'dart:async';
import 'dart:io';

import 'package:dbus/dbus.dart';

const _adapterInterface = 'org.bluez.Adapter1';
const _deviceInterface = 'org.bluez.Device1';
const _serviceInterface = 'org.bluez.GattService1';
const _characteristicInterface = 'org.bluez.GattCharacteristic1';
const _descriptorInterface = 'org.bluez.GattDescriptor1';

/// The service every mock peripheral has.
const echoService = '0000ffe0-0000-1000-8000-00805f9b34fb';

/// Answers each write with two notifications: the value, then the value with
/// every byte incremented.
const echoCharacteristic = '0000ffe1-0000-1000-8000-00805f9b34fb';

/// The user description of [echoCharacteristic].
const echoDescriptor = '00002901-0000-1000-8000-00805f9b34fb';

/// A BlueZ daemon on a private D-Bus with one adapter, which finds the
/// peripherals passed to [start] once discovery starts.
class MockBlueZ {
  MockBlueZ._(this._server, this._address, this._client);

  /// Starts the mock; connect to it with [connect]. Unless [running], the
  /// bus has no BlueZ on it until [run].
  static Future<MockBlueZ> start(
    List<String> peripherals, {
    bool running = true,
  }) async {
    final server = DBusServer();
    final address = await server.listenAddress(
      DBusAddress.unix(dir: Directory.systemTemp),
    );
    final client = DBusClient(address);
    final mock = MockBlueZ._(server, address, client);
    mock._adapter = _Adapter(mock, peripherals);
    if (running) await mock.run();
    return mock;
  }

  /// Puts BlueZ on the bus.
  Future<void> run() async {
    await _client.requestName('org.bluez');
    await _client.registerObject(
      DBusObject(DBusObjectPath('/'), isObjectManager: true),
    );
    await _client.registerObject(_adapter);
  }

  final DBusServer _server;
  final DBusAddress _address;
  final DBusClient _client;
  late final _Adapter _adapter;
  final List<DBusClient> _clients = [];

  /// Whether discovery is on.
  bool get discovering => _adapter._discovering;

  /// How long a connect takes; BlueZ refuses another one meanwhile.
  Duration connectDelay = Duration.zero;

  /// Whether a connect resolves the services too.
  bool resolveServices = true;

  /// How long discovery takes to find the peripherals.
  Duration discoveryDelay = Duration.zero;

  /// A client on the mock's bus.
  DBusClient connect() {
    final client = DBusClient(_address);
    _clients.add(client);
    return client;
  }

  /// Changes the MTU of the link to [address].
  Future<void> setMtu(String address, int mtu) async {
    for (final echo in _adapter._devices[address]!._gatt.whereType<_Echo>()) {
      echo._mtu = mtu;
      await echo.emitPropertiesChanged(
        _characteristicInterface,
        changedProperties: {'MTU': DBusUint16(mtu)},
      );
    }
  }

  /// Ends discovery without being asked, as powering off does.
  Future<void> interruptDiscovery() => _adapter._setDiscovering(false);

  /// Turns the adapter off and on. Only Powered is reported, so the end of
  /// discovery has to be told from that.
  Future<void> powerCycle() async {
    _adapter._discovering = false;
    for (final powered in [false, true]) {
      _adapter._powered = powered;
      await _adapter.emitPropertiesChanged(
        _adapterInterface,
        changedProperties: {'Powered': DBusBoolean(powered)},
      );
    }
  }

  /// The services discovery is filtered on, if any.
  List<String>? get filterUuids => _adapter._uuids;

  /// Drops the link to [address], as if the peripheral went away.
  Future<void> dropLink(String address) =>
      _adapter._devices[address]!._disconnect();

  /// Whether [address] has a link.
  bool isConnected(String address) =>
      _adapter._devices[address]?._connected ?? false;

  /// Brings the link to [address] back, as BlueZ does on its own for a
  /// trusted peripheral.
  Future<void> restoreLink(String address) =>
      _adapter._devices[address]!._connect();

  /// Reports a new advertisement from [address].
  Future<void> advertise(String address) =>
      _adapter._devices[address]!.emitPropertiesChanged(
        _deviceInterface,
        changedProperties: {'RSSI': const DBusInt16(-40)},
      );

  /// Removes the device object of [address], as BlueZ does with a device it
  /// has not seen for a while. Discovery finds it again as a new object.
  Future<void> removeDevice(String address) =>
      _adapter._remove(_adapter._devices[address]!);

  /// Finishes resolving the services of [address].
  Future<void> resolve(String address) =>
      _adapter._devices[address]!._resolve();

  /// Stops the mock and every client from [connect].
  Future<void> close() async {
    for (final client in _clients) {
      await client.close();
    }
    await _client.close();
    await _server.close();
  }
}

class _Adapter extends DBusObject {
  _Adapter(this._mock, this._peripherals)
      : super(DBusObjectPath('/org/bluez/hci0'));

  final MockBlueZ _mock;
  final List<String> _peripherals;
  final Map<String, _Device> _devices = {};
  bool _discovering = false;
  bool _powered = true;
  List<String>? _uuids;

  @override
  Map<String, Map<String, DBusValue>> get interfacesAndProperties => {
        _adapterInterface: {
          'Address': const DBusString('00:11:22:33:44:55'),
          'Powered': DBusBoolean(_powered),
          'Discovering': DBusBoolean(_discovering),
        },
      };

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall call) async {
    if (call.interface != _adapterInterface) {
      return DBusMethodErrorResponse.unknownInterface();
    }
    switch (call.name) {
      case 'SetDiscoveryFilter':
        _uuids = call.values[0]
            .asStringVariantDict()['UUIDs']
            ?.asStringArray()
            .toList();
        // A new filter applies to the discovery that is running.
        if (_discovering) await _find();
        return DBusMethodSuccessResponse();
      case 'StartDiscovery':
        if (_discovering) {
          return DBusMethodErrorResponse('org.bluez.Error.InProgress');
        }
        await _setDiscovering(true);
        final delay = _mock.discoveryDelay;
        if (delay == Duration.zero) {
          await _find();
        } else {
          unawaited(Future<void>.delayed(delay, _find));
        }
        return DBusMethodSuccessResponse();
      case 'StopDiscovery':
        if (!_discovering) {
          return DBusMethodErrorResponse('org.bluez.Error.Failed');
        }
        await _setDiscovering(false);
        return DBusMethodSuccessResponse();
      case 'RemoveDevice':
        final path = call.values[0] as DBusObjectPath;
        final device = _devices.values.where((d) => d.path == path).firstOrNull;
        if (device != null) await _remove(device);
        return DBusMethodSuccessResponse();
      default:
        return DBusMethodErrorResponse.unknownMethod();
    }
  }

  /// Finds the peripherals that pass the filter; each has only the echo
  /// service.
  Future<void> _find() async {
    if (!_discovering) return;
    final uuids = _uuids;
    if (uuids != null && !uuids.contains(echoService)) return;
    for (final address in _peripherals) {
      final known = _devices[address];
      if (known == null) {
        final device = _devices[address] = _Device(this, address);
        await _mock._client.registerObject(device);
      } else {
        await known.emitPropertiesChanged(
          _deviceInterface,
          changedProperties: {'RSSI': const DBusInt16(-42)},
        );
      }
    }
  }

  Future<void> _setDiscovering(bool value) async {
    _discovering = value;
    await emitPropertiesChanged(
      _adapterInterface,
      changedProperties: {'Discovering': DBusBoolean(value)},
    );
  }

  Future<void> _remove(_Device device) async {
    await device._disconnect();
    _devices.remove(device._address);
    await _mock._client.unregisterObject(device);
  }
}

class _Device extends DBusObject {
  _Device(this._adapter, this._address)
      : super(
          DBusObjectPath(
            '/org/bluez/hci0/dev_${_address.replaceAll(':', '_')}',
          ),
        );

  final _Adapter _adapter;
  final String _address;
  bool _connected = false;
  Completer<bool>? _pendingConnect;
  bool _resolved = false;
  bool _paired = false;
  final List<DBusObject> _gatt = [];

  /// The clients subscribed to [echoCharacteristic]. BlueZ keeps them across
  /// a dropped link and subscribes them again once the services resolve.
  final Set<String> _subscribers = {};

  @override
  Map<String, Map<String, DBusValue>> get interfacesAndProperties => {
        _deviceInterface: {
          'Address': DBusString(_address),
          'Name': const DBusString('Echo'),
          'Adapter': _adapter.path,
          'UUIDs': DBusArray.string(const [echoService]),
          'ManufacturerData': DBusDict(
            DBusSignature('q'),
            DBusSignature('v'),
            {
              const DBusUint16(0x0059):
                  DBusVariant(DBusArray.byte(const [1, 2, 3])),
            },
          ),
          'Connected': DBusBoolean(_connected),
          'ServicesResolved': DBusBoolean(_resolved),
          'Paired': DBusBoolean(_paired),
          'RSSI': const DBusInt16(-42),
        },
      };

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall call) async {
    if (call.interface != _deviceInterface) {
      return DBusMethodErrorResponse.unknownInterface();
    }
    switch (call.name) {
      case 'Connect':
        if (_pendingConnect != null) {
          return DBusMethodErrorResponse('org.bluez.Error.InProgress');
        }
        if (!_connected) {
          final pending = _pendingConnect = Completer<bool>();
          final timer = Timer(_adapter._mock.connectDelay, () {
            if (!pending.isCompleted) pending.complete(true);
          });
          final connect = await pending.future;
          timer.cancel();
          _pendingConnect = null;
          if (!connect) {
            return DBusMethodErrorResponse(
              'org.bluez.Error.Failed',
              [const DBusString('le-connection-abort-by-local')],
            );
          }
          await _connect();
        }
        return DBusMethodSuccessResponse();
      case 'Disconnect':
        // Cancels a connect still in progress, which then fails.
        final pending = _pendingConnect;
        if (pending != null && !pending.isCompleted) pending.complete(false);
        await _disconnect();
        return DBusMethodSuccessResponse();
      case 'Pair':
        _paired = true;
        await emitPropertiesChanged(
          _deviceInterface,
          changedProperties: {'Paired': const DBusBoolean(true)},
        );
        return DBusMethodSuccessResponse();
      default:
        return DBusMethodErrorResponse.unknownMethod();
    }
  }

  Future<void> _connect() async {
    final client = this.client!;
    final service = _GattObject(
      DBusObjectPath('${path.value}/service0010'),
      _serviceInterface,
      {
        'UUID': const DBusString(echoService),
        'Device': path,
        'Primary': const DBusBoolean(true),
      },
    );
    final characteristic = _Echo(service.path, this);
    final descriptor = _GattObject(
      DBusObjectPath('${characteristic.path.value}/desc0013'),
      _descriptorInterface,
      {
        'UUID': const DBusString(echoDescriptor),
        'Characteristic': characteristic.path,
      },
      value: 'Echo'.codeUnits,
    );
    _gatt.addAll([service, characteristic, descriptor]);
    for (final object in _gatt) {
      await client.registerObject(object);
    }
    _connected = true;
    _resolved = _adapter._mock.resolveServices;
    await emitPropertiesChanged(
      _deviceInterface,
      changedProperties: {
        'Connected': const DBusBoolean(true),
        'ServicesResolved': DBusBoolean(_resolved),
      },
    );
  }

  Future<void> _resolve() async {
    _resolved = true;
    await emitPropertiesChanged(
      _deviceInterface,
      changedProperties: {'ServicesResolved': const DBusBoolean(true)},
    );
  }

  Future<void> _disconnect() async {
    if (!_connected) return;
    _connected = false;
    _resolved = false;
    for (final object in _gatt.reversed) {
      await client!.unregisterObject(object);
    }
    _gatt.clear();
    await emitPropertiesChanged(
      _deviceInterface,
      changedProperties: {
        'ServicesResolved': const DBusBoolean(false),
        'Connected': const DBusBoolean(false),
      },
    );
  }
}

/// A service or descriptor: fixed properties, and a value to read and write.
class _GattObject extends DBusObject {
  _GattObject(
    super.path,
    this._interface,
    this._properties, {
    List<int> value = const [],
  }) : _value = value;

  final String _interface;
  final Map<String, DBusValue> _properties;
  List<int> _value;

  @override
  Map<String, Map<String, DBusValue>> get interfacesAndProperties =>
      {_interface: _properties};

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall call) async {
    if (call.interface != _interface) {
      return DBusMethodErrorResponse.unknownInterface();
    }
    switch (call.name) {
      case 'ReadValue':
        return DBusMethodSuccessResponse([DBusArray.byte(_value)]);
      case 'WriteValue':
        _value = call.values[0].asByteArray().toList();
        return DBusMethodSuccessResponse();
      default:
        return DBusMethodErrorResponse.unknownMethod();
    }
  }
}

class _Echo extends DBusObject {
  _Echo(DBusObjectPath service, this._device)
      : _service = service,
        super(DBusObjectPath('${service.value}/char0011'));

  final DBusObjectPath _service;
  final _Device _device;
  Set<String> get _subscribers => _device._subscribers;
  bool get _notifying => _subscribers.isNotEmpty && _device._resolved;
  List<int> _value = const [0];
  int _mtu = 247;

  @override
  Map<String, Map<String, DBusValue>> get interfacesAndProperties => {
        _characteristicInterface: {
          'UUID': const DBusString(echoCharacteristic),
          'Service': _service,
          'Value': DBusArray.byte(_value),
          'Notifying': DBusBoolean(_notifying),
          'Flags': DBusArray.string(
            const ['read', 'write', 'write-without-response', 'notify'],
          ),
          'MTU': DBusUint16(_mtu),
        },
      };

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall call) async {
    if (call.interface != _characteristicInterface) {
      return DBusMethodErrorResponse.unknownInterface();
    }
    switch (call.name) {
      case 'ReadValue':
        return DBusMethodSuccessResponse([DBusArray.byte(_value)]);
      case 'WriteValue':
        final value = call.values[0].asByteArray().toList();
        _value = value;
        if (_notifying) {
          // Two in a row, the way receipts arrive during an update.
          for (final notification in [
            value,
            [for (final byte in value) (byte + 1) & 0xFF],
          ]) {
            await emitPropertiesChanged(
              _characteristicInterface,
              changedProperties: {'Value': DBusArray.byte(notification)},
            );
          }
        }
        return DBusMethodSuccessResponse();
      case 'StartNotify':
        // A client BlueZ kept across a dropped link is subscribed again once
        // the services resolve; until then it answers InProgress.
        if (!_subscribers.add(call.sender!) && !_device._resolved) {
          return DBusMethodErrorResponse('org.bluez.Error.InProgress');
        }
        return DBusMethodSuccessResponse();
      case 'StopNotify':
        _subscribers.remove(call.sender);
        return DBusMethodSuccessResponse();
      default:
        return DBusMethodErrorResponse.unknownMethod();
    }
  }
}

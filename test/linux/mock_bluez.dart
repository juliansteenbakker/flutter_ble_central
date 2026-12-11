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

  /// Starts the mock; connect to it with [connect].
  static Future<MockBlueZ> start(List<String> peripherals) async {
    final server = DBusServer();
    final address = await server.listenAddress(
      DBusAddress.unix(dir: Directory.systemTemp),
    );
    final client = DBusClient(address);
    final mock = MockBlueZ._(server, address, client);
    await client.requestName('org.bluez');
    await client.registerObject(
      DBusObject(DBusObjectPath('/'), isObjectManager: true),
    );
    await client.registerObject(mock._adapter = _Adapter(mock, peripherals));
    return mock;
  }

  final DBusServer _server;
  final DBusAddress _address;
  final DBusClient _client;
  late final _Adapter _adapter;
  final List<DBusClient> _clients = [];

  /// Whether discovery is on.
  bool get discovering => _adapter._discovering;

  /// A client on the mock's bus.
  DBusClient connect() {
    final client = DBusClient(_address);
    _clients.add(client);
    return client;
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
        await _find();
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
        if (device != null) {
          await device._disconnect();
          _devices.remove(device._address);
          await _mock._client.unregisterObject(device);
        }
        return DBusMethodSuccessResponse();
      default:
        return DBusMethodErrorResponse.unknownMethod();
    }
  }

  /// Finds the peripherals that pass the filter; each has only the echo
  /// service.
  Future<void> _find() async {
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
  bool _paired = false;
  final List<DBusObject> _gatt = [];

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
          'ServicesResolved': DBusBoolean(_connected),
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
        if (!_connected) await _connect();
        return DBusMethodSuccessResponse();
      case 'Disconnect':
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
    final characteristic = _Echo(service.path);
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
    await emitPropertiesChanged(
      _deviceInterface,
      changedProperties: {
        'Connected': const DBusBoolean(true),
        'ServicesResolved': const DBusBoolean(true),
      },
    );
  }

  Future<void> _disconnect() async {
    if (!_connected) return;
    _connected = false;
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
  _Echo(DBusObjectPath service)
      : _service = service,
        super(DBusObjectPath('${service.value}/char0011'));

  final DBusObjectPath _service;
  bool _notifying = false;
  List<int> _value = const [0];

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
          'MTU': const DBusUint16(247),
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
        _notifying = true;
        return DBusMethodSuccessResponse();
      case 'StopNotify':
        _notifying = false;
        return DBusMethodSuccessResponse();
      default:
        return DBusMethodErrorResponse.unknownMethod();
    }
  }
}

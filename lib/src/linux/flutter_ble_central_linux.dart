import 'dart:async';

import 'package:bluez/bluez.dart';
import 'package:dbus/dbus.dart';
import 'package:flutter/services.dart';
import 'package:flutter_ble_central/src/core/ble_central_platform.dart';

const _bluez = 'org.bluez';
const _adapterInterface = 'org.bluez.Adapter1';
const _deviceInterface = 'org.bluez.Device1';
const _serviceInterface = 'org.bluez.GattService1';
const _characteristicInterface = 'org.bluez.GattCharacteristic1';
const _descriptorInterface = 'org.bluez.GattDescriptor1';

// Values of the Dart enums that cross the channel.
const _stateUnknown = 0;
const _stateUnsupported = 1;
const _statePoweredOff = 3;
const _stateIdle = 4;
const _permissionGranted = 0;
const _permissionTurnedOff = 5;
const _permissionUnsupported = 6;
const _permissionReady = 8;
const _gattDisconnected = 0;
const _gattConnecting = 1;
const _gattConnected = 2;
const _bondNone = 10;
const _bondBonding = 11;
const _bondBonded = 12;

/// The Linux implementation, over BlueZ on the system D-Bus.
///
/// Addresses are the `AA:BB:CC:DD:EE:FF` form BlueZ uses. BlueZ chooses the
/// MTU, connection interval and PHY itself; `requestMtu` reports the MTU in
/// use, and the calls that set the others throw `unsupported`, as do reliable
/// write and `readRssi`.
class FlutterBleCentralLinux extends BleCentralPlatform {
  /// Creates the implementation on [bus], the system bus by default.
  FlutterBleCentralLinux({DBusClient? bus}) : _bus = bus;

  /// Makes this the implementation in use.
  static void registerWith() {
    BleCentralPlatform.instance = FlutterBleCentralLinux();
  }

  DBusClient? _bus;
  BlueZClient? _client;
  Future<BlueZClient>? _opening;
  BlueZAdapter? _adapter;

  final Map<String, StreamController<Object?>> _events = {};
  final Map<String, _Peripheral> _peripherals = {};
  final Map<String, Future<void>> _connecting = {};
  final Set<String> _cancelled = {};
  final List<StreamSubscription<Object?>> _scanSubscriptions = [];
  Set<String> _scanServices = const {};

  // Discovery is shared by the app's scan and the scans connect runs to find
  // a peripheral, and stops when neither needs it.
  bool _scanning = false;
  int _lookups = 0;
  bool _discovering = false;

  @override
  Stream<Object?> events(String name) {
    final controller = _controller(name);
    if (name == 'ble_state_changed') {
      // A listener asks nothing, so it is told the state when it arrives.
      controller.onListen ??=
          () => unawaited(_state().then((state) => _publish(name, state)));
    }
    return controller.stream;
  }

  StreamController<Object?> _controller(String name) =>
      _events.putIfAbsent(name, StreamController<Object?>.broadcast);

  void _publish(String name, Object? event) {
    final controller = _events[name];
    if (controller != null && controller.hasListener) controller.add(event);
  }

  void _publishState(String address, int state) =>
      _publish('connection_state', {'address': address, 'state': state});

  @override
  Future<T?> invokeMethod<T>(String method, [Object? arguments]) async {
    final args = arguments is Map ? arguments : const <Object?, Object?>{};
    String address() => _normalize(args['address']! as String);
    final Object? result;
    switch (method) {
      case 'isSupported':
        result = await _tryAdapter() != null;
      case 'isBluetoothOn':
        result = (await _tryAdapter())?.powered ?? false;
      case 'enableBluetooth':
        final adapter = await _tryAdapter();
        if (adapter != null && !adapter.powered) {
          // Refused, for one when rfkill blocks the adapter.
          await adapter.setPowered(true).catchError((_) {});
        }
        result = adapter?.powered ?? false;
      case 'requestPermission' || 'hasPermission':
        // Access to BlueZ is granted by D-Bus policy, not asked for.
        result = await _tryAdapter() != null
            ? _permissionGranted
            : _permissionUnsupported;
      case 'start':
        result = await _guard('startScan', () => _startScan(args));
      case 'stop':
        await _stopScan();
        result = _permissionReady;
      case 'connect':
        await _connectOnce(address(), args['timeout'] as int? ?? 15);
        result = null;
      case 'disconnect':
        await _guard('CONNECTION_ERROR', () => _disconnect(address()));
        result = null;
      case 'getConnectionState':
        final device = await _device(address());
        result =
            device?.connected ?? false ? _gattConnected : _gattDisconnected;
      case 'discoverServices':
        final peripheral = _peripheral(address(), 'SERVICE_DISCOVERY_ERROR');
        result = await _guard('SERVICE_DISCOVERY_ERROR', peripheral.discover);
      case 'readCharacteristic':
        result = await _peripheral(address(), 'READ_ERROR').read(
          _characteristic(args),
        );
      case 'writeCharacteristic':
        await _peripheral(address(), 'WRITE_ERROR').write(
          _characteristic(args),
          args['value']! as Uint8List,
          withoutResponse: args['withoutResponse'] as bool? ?? false,
        );
        result = null;
      case 'setCharacteristicNotification':
        await _peripheral(address(), 'NOTIFICATION_ERROR').setNotification(
          _characteristic(args),
          enable: args['enable']! as bool,
        );
        result = null;
      case 'readDescriptor':
        result = await _peripheral(address(), 'READ_DESCRIPTOR_ERROR')
            .read(_descriptor(args));
      case 'writeDescriptor':
        await _peripheral(address(), 'WRITE_DESCRIPTOR_ERROR').write(
          _descriptor(args),
          args['value']! as Uint8List,
          withoutResponse: false,
        );
        result = null;
      case 'requestMtu':
        result = await _peripheral(address(), 'MTU_ERROR').mtu();
      case 'createBond':
        await _createBond(address());
        result = null;
      case 'removeBond':
        final device = await _device(address());
        if (device != null) {
          await _guard('BOND_ERROR', () => device.adapter.removeDevice(device));
        }
        _peripherals.remove(address())?.close();
        _publish('bond_state', {'address': address(), 'bondState': _bondNone});
        result = null;
      case 'getBondState':
        final device = await _device(address());
        result = device?.paired ?? false ? _bondBonded : _bondNone;
      default:
        throw PlatformException(
          code: 'unsupported',
          message: '$method is not supported on Linux',
        );
    }
    return result as T?;
  }

  /// Runs [body], reporting what BlueZ or a wait throws as [code].
  static Future<R> _guard<R>(String code, Future<R> Function() body) async {
    try {
      return await body();
    } on PlatformException {
      rethrow;
    } on Object catch (e) {
      throw PlatformException(code: code, message: '$e');
    }
  }

  Future<BlueZClient> _client0() {
    final client = _client;
    if (client != null) return Future.value(client);
    return _opening ??= () async {
      final ownBus = _bus == null;
      final bus = _bus ??= DBusClient.system();
      final client = BlueZClient(bus: bus);
      try {
        await client.connect();
      } on Object {
        // Not cached, so the next call tries again.
        _opening = null;
        await client.close();
        if (ownBus) {
          _bus = null;
          await bus.close();
        }
        rethrow;
      }
      _watchAdapters(client);
      return _client = client;
    }();
  }

  Future<BlueZAdapter?> _tryAdapter() async {
    try {
      final client = await _client0();
      final current = _adapter;
      final adapters = client.adapters;
      if (adapters.isEmpty) return null;
      // Each call wraps the adapter anew, so they compare by address.
      for (final adapter in adapters) {
        if (adapter.address == current?.address) return _adapter = adapter;
      }
      return _adapter =
          adapters.firstWhere((a) => a.powered, orElse: () => adapters.first);
    } on Object {
      // No BlueZ, or no access to it.
      return null;
    }
  }

  Future<BlueZAdapter> _requireAdapter() async =>
      await _tryAdapter() ??
      (throw PlatformException(
        code: 'unsupported',
        message: 'No Bluetooth adapter found',
      ));

  Future<int> _state() async {
    try {
      await _client0();
    } on Object {
      // BlueZ may not be up yet, which says nothing about the adapter.
      return _stateUnknown;
    }
    return _stateOf(await _tryAdapter());
  }

  static int _stateOf(BlueZAdapter? adapter) => adapter == null
      ? _stateUnsupported
      : adapter.powered
          ? _stateIdle
          : _statePoweredOff;

  void _watchAdapters(BlueZClient client) {
    void publishState() {
      final adapter =
          _adapter ?? (client.adapters.isEmpty ? null : client.adapters.first);
      _publish('ble_state_changed', _stateOf(adapter));
    }

    void watch(BlueZAdapter adapter) {
      adapter.propertiesChanged.listen((changed) {
        if (changed.contains('Powered')) publishState();
        // Powering off, for one, ends discovery without asking.
        if ((changed.contains('Discovering') && !adapter.discovering ||
                changed.contains('Powered') && !adapter.powered) &&
            adapter.address == _adapter?.address) {
          _discovering = false;
        }
      });
    }

    client.adapters.forEach(watch);
    client.adapterAdded.listen((adapter) {
      watch(adapter);
      publishState();
    });
    client.deviceRemoved.listen((device) {
      final peripheral = _peripherals[device.address.toUpperCase()];
      if (peripheral != null && peripheral.device.path == device.path) {
        _forget(peripheral);
      }
    });
    client.adapterRemoved.listen((_) {
      _adapter = null;
      publishState();
    });
  }

  Future<BlueZDevice?> _device(String address) async {
    final adapter = await _requireAdapter();
    final client = await _client0();
    for (final device in client.devices) {
      if (device.address.toUpperCase() == address &&
          device.adapter.address == adapter.address) {
        return device;
      }
    }
    return null;
  }

  _Peripheral _peripheral(String address, [String code = 'CONNECTION_ERROR']) =>
      _peripherals[address] ??
      (throw PlatformException(code: code, message: 'Device not connected'));

  /// Drops [peripheral], whose connect failed or whose device BlueZ removed.
  void _forget(_Peripheral peripheral) {
    final address = peripheral._address;
    if (identical(_peripherals[address], peripheral)) {
      _peripherals.remove(address);
    }
    peripheral.close();
  }

  // Scanning

  Future<int> _startScan(Map<Object?, Object?> settings) async {
    final adapter = await _tryAdapter();
    if (adapter == null) return _permissionUnsupported;
    if (!adapter.powered) return _permissionTurnedOff;
    final client = await _client0();

    await _stopScan();
    _scanServices = {
      for (final uuid in settings['serviceUuids'] as List<Object?>? ?? [])
        _normalizeUuid(uuid! as String),
    };
    bool onAdapter(BlueZDevice d) => d.adapter.address == adapter.address;
    void watch(BlueZDevice device) => _scanSubscriptions.add(
          // An advertisement shows up as a change of its signal strength or
          // of what it carries.
          device.propertiesChanged.listen((changed) {
            if (changed.any(_advertised.contains)) _report(device);
          }),
        );
    _scanSubscriptions.add(
      client.deviceAdded.where(onAdapter).listen((device) {
        watch(device);
        _report(device);
      }),
    );
    client.devices.where(onAdapter).forEach(watch);

    _scanning = true;
    try {
      await _setFilter(adapter);
      await _startDiscovery(adapter);
    } on Object {
      await _stopScan();
      rethrow;
    }
    return _permissionReady;
  }

  static const _advertised = {
    'RSSI',
    'ManufacturerData',
    'ServiceData',
    'UUIDs',
    'Name',
  };

  void _report(BlueZDevice device) {
    final services = [for (final uuid in device.uuids) '$uuid'];
    if (_scanServices.isNotEmpty &&
        !services.any((u) => _scanServices.contains(_normalizeUuid(u)))) {
      return;
    }
    final name = device.name.isEmpty ? null : device.name;
    _publish('scan_result', {
      'device': {'address': device.address, 'name': name},
      'rssi': device.rssi,
      'scanRecord': {
        'deviceName': name,
        'manufacturerSpecificData': device.manufacturerData.isEmpty
            ? null
            : {
                for (final MapEntry(:key, :value)
                    in device.manufacturerData.entries)
                  '${key.id}': Uint8List.fromList(value),
              },
        'serviceData': {
          for (final MapEntry(:key, :value) in device.serviceData.entries)
            '$key': Uint8List.fromList(value),
        },
        'serviceUuids': services,
      },
    });
  }

  Future<void> _stopScan() async {
    for (final subscription in _scanSubscriptions) {
      await subscription.cancel();
    }
    _scanSubscriptions.clear();
    if (!_scanning) return;
    _scanning = false;
    await _releaseDiscovery();
  }

  /// A connect looking for its peripheral needs every device, so the app's
  /// services are only filtered in [_report] meanwhile.
  Future<void> _setFilter(BlueZAdapter adapter) => adapter.setDiscoveryFilter(
        uuids: _lookups > 0 || _scanServices.isEmpty
            ? null
            : _scanServices.toList(),
        transport: 'le',
        duplicateData: _scanning ? true : null,
      );

  Future<void> _startDiscovery(BlueZAdapter adapter) async {
    if (_discovering) return;
    try {
      await adapter.startDiscovery();
    } on BlueZInProgressException {
      // This client's discovery is already running.
    }
    _discovering = true;
  }

  Future<void> _releaseDiscovery() async {
    if (_scanning || _lookups > 0) return;
    _discovering = false;
    await _adapter?.stopDiscovery().catchError((_) {});
  }

  // Connections

  /// BlueZ refuses a second Connect while one is running, so a second caller
  /// waits for the first.
  Future<void> _connectOnce(String address, int timeoutSeconds) async {
    final pending = _connecting[address];
    if (pending != null) {
      await pending;
      return;
    }
    final connecting = _connect(address, timeoutSeconds);
    _connecting[address] = connecting;
    try {
      await connecting;
    } finally {
      unawaited(_connecting.remove(address));
      _cancelled.remove(address);
    }
  }

  /// Disconnects only what this plugin connected, and cancels a connect that
  /// is still running.
  Future<void> _disconnect(String address) async {
    final peripheral = _peripherals[address];
    if (_connecting.containsKey(address)) {
      _cancelled.add(address);
      final device = peripheral?.device ?? await _device(address);
      await device?.disconnect();
    } else if (peripheral != null && peripheral.device.connected) {
      await peripheral.device.disconnect();
    }
  }

  void _throwIfCancelled(String address) {
    if (_cancelled.contains(address)) {
      throw PlatformException(
        code: 'CONNECTION_ERROR',
        message: 'Connect cancelled by disconnect',
      );
    }
  }

  Future<void> _connect(String address, int timeoutSeconds) async {
    final timeout = Duration(seconds: timeoutSeconds);
    final device = await _device(address) ??
        await _guard('CONNECTION_ERROR', () => _discover(address, timeout));
    if (device == null) {
      throw PlatformException(
        code: 'CONNECTION_ERROR',
        message: 'No peripheral with that address is in range',
      );
    }
    _throwIfCancelled(address);
    // A peripheral outlives a dropped link, so BlueZ reconnecting a trusted
    // device on its own is still reported. A new device object needs a new one.
    final known = _peripherals[address];
    final _Peripheral peripheral;
    if (known != null && known.device.path == device.path) {
      peripheral = known;
    } else {
      if (known != null) _forget(known);
      peripheral = _peripherals[address] = _Peripheral(this, device);
    }
    if (device.connected) {
      _publishState(address, _gattConnected);
      return;
    }
    _publishState(address, _gattConnecting);
    try {
      await device.connect().timeout(timeout);
    } on Object catch (e) {
      _publishState(address, _gattDisconnected);
      _forget(peripheral);
      await device.disconnect().catchError((_) {});
      throw PlatformException(code: 'CONNECTION_ERROR', message: '$e');
    }
  }

  /// Scans until BlueZ knows [address]; it only connects to devices it has
  /// seen advertise.
  Future<BlueZDevice?> _discover(String address, Duration timeout) async {
    final adapter = await _requireAdapter();
    final client = await _client0();
    final found = client.deviceAdded
        .where(
          (d) =>
              d.address.toUpperCase() == address &&
              d.adapter.address == adapter.address,
        )
        .cast<BlueZDevice?>()
        .first
        .timeout(timeout, onTimeout: () => null);
    _lookups++;
    try {
      await _setFilter(adapter);
      await _startDiscovery(adapter);
      return await found ?? await _device(address);
    } finally {
      _lookups--;
      if (_lookups == 0 && _scanning) {
        await _setFilter(adapter).catchError((_) {});
      }
      await _releaseDiscovery();
    }
  }

  Future<void> _createBond(String address) async {
    final device = await _device(address);
    if (device == null) {
      throw PlatformException(
        code: 'BOND_ERROR',
        message: 'No peripheral with that address is known',
      );
    }
    if (device.paired) {
      _publish('bond_state', {'address': address, 'bondState': _bondBonded});
      return;
    }
    _publish('bond_state', {'address': address, 'bondState': _bondBonding});
    // Pairing may wait on the user, so the outcome only goes to the stream.
    unawaited(() async {
      try {
        await device.pair();
      } on Object {
        // Refused, or a ceremony needing input no agent answered.
      }
      _publish('bond_state', {
        'address': address,
        'bondState': device.paired ? _bondBonded : _bondNone,
      });
    }());
  }

  DBusClient get _busOrThrow => _bus!;

  /// Closes the D-Bus connection, if this implementation opened it.
  Future<void> close() async {
    await _stopScan();
    for (final peripheral in _peripherals.values) {
      peripheral.close();
    }
    _peripherals.clear();
    await _client?.close();
    _client = null;
    _opening = null;
    _adapter = null;
  }
}

typedef _Key = ({String service, String characteristic, String? descriptor});

_Key _characteristic(Map<Object?, Object?> args) => (
      service: _normalizeUuid(args['serviceUuid']! as String),
      characteristic: _normalizeUuid(args['characteristicUuid']! as String),
      descriptor: null,
    );

_Key _descriptor(Map<Object?, Object?> args) => (
      service: _normalizeUuid(args['serviceUuid']! as String),
      characteristic: _normalizeUuid(args['characteristicUuid']! as String),
      descriptor: _normalizeUuid(args['descriptorUuid']! as String),
    );

/// One peripheral and the GATT objects BlueZ made for it.
class _Peripheral {
  _Peripheral(this._owner, this.device) {
    _connection = device.propertiesChanged.listen((changed) {
      if (!changed.contains('Connected')) return;
      _owner._publish('connection_state', {
        'address': _address,
        'state': device.connected ? _gattConnected : _gattDisconnected,
      });
      if (!device.connected) _dropNotifications();
    });
  }

  final FlutterBleCentralLinux _owner;
  final BlueZDevice device;
  late final StreamSubscription<List<String>> _connection;
  Map<_Key, DBusObjectPath> _paths = {};
  final Map<_Key, StreamSubscription<DBusPropertiesChangedSignal>>
      _notifications = {};
  int _mtu = 23;
  final _closed = Completer<void>();

  String get _address => device.address.toUpperCase();

  static PlatformException _discoveryError(String message) =>
      PlatformException(code: 'SERVICE_DISCOVERY_ERROR', message: message);

  Future<List<Object?>> discover() async {
    if (!device.servicesResolved) {
      if (!device.connected && !_owner._connecting.containsKey(_address)) {
        throw _discoveryError('Device not connected');
      }
      // Ends early when the link drops or BlueZ removes the device.
      final done = Completer<void>();
      void finish() {
        if (!done.isCompleted) done.complete();
      }

      final changes = device.propertiesChanged.listen((changed) {
        if (changed.contains('ServicesResolved') && device.servicesResolved ||
            changed.contains('Connected') && !device.connected) {
          finish();
        }
      });
      unawaited(_closed.future.then((_) => finish()));
      try {
        await done.future.timeout(
          const Duration(seconds: 30),
          onTimeout: () => throw _discoveryError('Service discovery timed out'),
        );
      } finally {
        await changes.cancel();
      }
      if (_closed.isCompleted || !device.servicesResolved) {
        throw _discoveryError('Device not connected');
      }
    }
    final Map<DBusObjectPath, Map<String, Map<String, DBusValue>>> objects;
    try {
      objects = await DBusRemoteObjectManager(
        _owner._busOrThrow,
        name: _bluez,
        path: DBusObjectPath('/'),
      ).getManagedObjects();
    } on DBusMethodResponseException catch (e) {
      throw _discoveryError('$e');
    }

    String? text(DBusObjectPath path, String interface, String name) =>
        switch (objects[path]?[interface]?[name]) {
          // An object path is a string too.
          final DBusString value => value.value,
          _ => null,
        };
    List<String> flags(DBusObjectPath path) =>
        switch (objects[path]?[_characteristicInterface]?['Flags']) {
          final DBusArray value => value.asStringArray().toList(),
          _ => const [],
        };

    final adapters = {
      for (final path in objects.keys)
        if (text(path, _adapterInterface, 'Address') == device.adapter.address)
          path.value,
    };
    final devicePath = objects.keys
        .where(
          (path) =>
              text(path, _deviceInterface, 'Address')?.toUpperCase() ==
                  _address &&
              adapters.contains(text(path, _deviceInterface, 'Adapter')),
        )
        .firstOrNull
        ?.value;
    if (devicePath == null) throw _discoveryError('Device not found');

    final paths = <_Key, DBusObjectPath>{};
    final services = <Object?>[];
    var mtu = 23;
    for (final servicePath in objects.keys) {
      if (text(servicePath, _serviceInterface, 'Device') != devicePath) {
        continue;
      }
      final serviceUuid =
          _normalizeUuid(text(servicePath, _serviceInterface, 'UUID')!);
      final characteristics = <Object?>[];
      for (final path in objects.keys) {
        if (text(path, _characteristicInterface, 'Service') !=
            servicePath.value) {
          continue;
        }
        final uuid =
            _normalizeUuid(text(path, _characteristicInterface, 'UUID')!);
        final key =
            (service: serviceUuid, characteristic: uuid, descriptor: null);
        paths.putIfAbsent(key, () => path);
        // The MTU property arrived in BlueZ 5.62.
        if (objects[path]?[_characteristicInterface]?['MTU']
            case final DBusUint16 value) {
          if (value.value > mtu) mtu = value.value;
        }
        final descriptors = <Object?>[];
        for (final descriptorPath in objects.keys) {
          if (text(descriptorPath, _descriptorInterface, 'Characteristic') !=
              path.value) {
            continue;
          }
          final descriptorUuid = _normalizeUuid(
            text(descriptorPath, _descriptorInterface, 'UUID')!,
          );
          paths.putIfAbsent(
            (
              service: serviceUuid,
              characteristic: uuid,
              descriptor: descriptorUuid
            ),
            () => descriptorPath,
          );
          descriptors.add({
            'uuid': descriptorUuid,
            'characteristicUuid': uuid,
            'serviceUuid': serviceUuid,
          });
        }
        final f = flags(path);
        characteristics.add({
          'uuid': uuid,
          'serviceUuid': serviceUuid,
          'properties': {
            'broadcast': f.contains('broadcast'),
            'read': f.contains('read'),
            'writeWithoutResponse': f.contains('write-without-response'),
            'write': f.contains('write'),
            'notify': f.contains('notify'),
            'indicate': f.contains('indicate'),
            'authenticatedSignedWrites':
                f.contains('authenticated-signed-writes'),
            'extendedProperties': f.contains('extended-properties'),
          },
          'descriptors': descriptors,
        });
      }
      services.add({
        'uuid': serviceUuid,
        'isPrimary': objects[servicePath]?[_serviceInterface]?['Primary'] !=
            const DBusBoolean(false),
        'characteristics': characteristics,
      });
    }
    _paths = paths;
    if (mtu != _mtu) {
      _mtu = mtu;
      _owner._publish('mtu_changed', {'address': _address, 'mtu': mtu});
    }
    return services;
  }

  Future<int> mtu() async {
    if (!device.connected) {
      throw PlatformException(
        code: 'MTU_ERROR',
        message: 'Device not connected',
      );
    }
    var mtu = 23;
    for (final service in device.gattServices) {
      for (final characteristic in service.characteristics) {
        final value = characteristic.mtu;
        if (value != null && value > mtu) mtu = value;
      }
    }
    if (mtu != _mtu) {
      _mtu = mtu;
      _owner._publish('mtu_changed', {'address': _address, 'mtu': mtu});
    }
    return mtu;
  }

  DBusRemoteObject _object(_Key key, String code) {
    final path = _paths[key];
    if (path == null) {
      throw PlatformException(
        code: code,
        message: '${key.descriptor ?? key.characteristic} was not discovered; '
            'call discoverServices first',
      );
    }
    return DBusRemoteObject(_owner._busOrThrow, name: _bluez, path: path);
  }

  String _interface(_Key key) =>
      key.descriptor == null ? _characteristicInterface : _descriptorInterface;

  Future<Uint8List> read(_Key key) async {
    final code =
        key.descriptor == null ? 'READ_ERROR' : 'READ_DESCRIPTOR_ERROR';
    try {
      final result = await _object(key, code).callMethod(
        _interface(key),
        'ReadValue',
        [DBusDict.stringVariant({})],
        replySignature: DBusSignature('ay'),
      );
      return Uint8List.fromList(result.returnValues[0].asByteArray().toList());
    } on DBusMethodResponseException catch (e) {
      throw PlatformException(code: code, message: '$e');
    }
  }

  Future<void> write(
    _Key key,
    Uint8List value, {
    required bool withoutResponse,
  }) async {
    final code =
        key.descriptor == null ? 'WRITE_ERROR' : 'WRITE_DESCRIPTOR_ERROR';
    try {
      await _object(key, code).callMethod(
        _interface(key),
        'WriteValue',
        [
          DBusArray.byte(value),
          DBusDict.stringVariant({
            if (key.descriptor == null)
              'type': DBusString(withoutResponse ? 'command' : 'request'),
          }),
        ],
        replySignature: DBusSignature(''),
      );
    } on DBusMethodResponseException catch (e) {
      throw PlatformException(code: code, message: '$e');
    }
  }

  /// Turns notifications of [key] on or off.
  ///
  /// The values come from the characteristic object's own signals:
  /// `package:bluez` reports a notification as a changed property name only,
  /// so two that arrive together would read the same value.
  Future<void> setNotification(_Key key, {required bool enable}) async {
    final object = _object(key, 'NOTIFICATION_ERROR');
    if (!enable) {
      await _notifications.remove(key)?.cancel();
      await object
          .callMethod(
            _characteristicInterface,
            'StopNotify',
            [],
            replySignature: DBusSignature(''),
          )
          .catchError((_) => DBusMethodSuccessResponse());
      return;
    }
    if (_notifications.containsKey(key)) return;
    // Listening first registers the match rule before any value can come.
    final subscription = object.propertiesChanged
        .where((s) => s.propertiesInterface == _characteristicInterface)
        .listen((signal) {
      final value = signal.changedProperties['Value'];
      if (value is DBusArray) {
        _owner._publish('characteristic_value', {
          'address': _address,
          'serviceUuid': key.service,
          'characteristicUuid': key.characteristic,
          'value': Uint8List.fromList(value.asByteArray().toList()),
        });
      }
    });
    try {
      await object.callMethod(
        _characteristicInterface,
        'StartNotify',
        [],
        replySignature: DBusSignature(''),
      );
    } on Object catch (e) {
      // BlueZ keeps a subscription across a dropped link and renews it once
      // the services resolve again; until then it answers InProgress. That
      // renewal can still fail, which this reports as success.
      final subscribed = e is DBusMethodResponseException &&
          e.errorName == 'org.bluez.Error.InProgress';
      if (!subscribed) {
        await subscription.cancel();
        throw PlatformException(code: 'NOTIFICATION_ERROR', message: '$e');
      }
    }
    _notifications[key] = subscription;
  }

  void _dropNotifications() {
    for (final subscription in _notifications.values) {
      unawaited(subscription.cancel());
    }
    _notifications.clear();
  }

  void close() {
    if (!_closed.isCompleted) _closed.complete();
    _dropNotifications();
    unawaited(_connection.cancel());
  }
}

/// [address] in the form BlueZ reports it.
String _normalize(String address) => address.toUpperCase();

/// [uuid] in its lowercase 128-bit form.
String _normalizeUuid(String uuid) {
  final value = uuid.trim().toLowerCase();
  return switch (value.length) {
    4 => '0000$value-0000-1000-8000-00805f9b34fb',
    8 => '$value-0000-1000-8000-00805f9b34fb',
    _ => value,
  };
}

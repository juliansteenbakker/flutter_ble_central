/*
 * Copyright (c) 2022. Julian Steenbakker.
 * All rights reserved. Use of this source code is governed by a
 * BSD-style license that can be found in the LICENSE file.
 */

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_ble_central/src/core/ble_central_platform.dart';
import 'package:flutter_ble_central/src/core/host.dart';
import 'package:flutter_ble_central/src/models/bluetooth_device.dart';
import 'package:flutter_ble_central/src/models/enums/bond_state.dart';
import 'package:flutter_ble_central/src/models/enums/central_bluetooth_state.dart';
import 'package:flutter_ble_central/src/models/enums/central_state.dart';
import 'package:flutter_ble_central/src/models/enums/connection_priority.dart';
import 'package:flutter_ble_central/src/models/enums/gatt_connection_state.dart';
import 'package:flutter_ble_central/src/models/enums/gatt_phy.dart';
import 'package:flutter_ble_central/src/models/gatt_events.dart';
import 'package:flutter_ble_central/src/models/gatt_service.dart';
import 'package:flutter_ble_central/src/models/scan_result.dart';
import 'package:flutter_ble_central/src/models/scan_settings.dart';

/// Main class for Flutter BLE Central plugin
class FlutterBleCentral {
  /// Singleton factory
  factory FlutterBleCentral() {
    return _instance;
  }

  /// Singleton constructor
  FlutterBleCentral._internal();

  /// Singleton instance
  static final FlutterBleCentral _instance = FlutterBleCentral._internal();

  /// Tag for logging
  static const tag = 'flutter_ble_central:';

  /// Enables or disables timing statistics logging for scan result processing.
  ///
  /// When enabled, the native handlers will log timing information for each
  /// scan result publish operation, which is useful for performance monitoring.
  ///
  /// Default is `false`.
  bool enableTimingStats = false;

  BleCentralPlatform get _platform => BleCentralPlatform.instance;

  /// Drops the streams made from a platform that has since been replaced.
  void _syncStreams() {
    final platform = BleCentralPlatform.instance;
    if (!identical(platform, _streamsFrom)) {
      _streamsFrom = platform;
      _rawScanResult = null;
      _scanResult = null;
      _scanError = null;
      _centralState = null;
      _connectionState = null;
      _characteristicValue = null;
      _bondState = null;
      _mtu = null;
    }
  }

  BleCentralPlatform? _streamsFrom;

  // One per channel: a second listen to a fresh event channel stream would
  // take the events away from the first.
  Stream<Object?>? _rawScanResult;
  Stream<ScanResult>? _scanResult;
  StreamTransformer<dynamic, ScanResult>? _scanResultTransformer;

  Stream<int>? _scanError;
  Stream<CentralState>? _centralState;
  Stream<ConnectionStateChange>? _connectionState;
  Stream<CharacteristicValue>? _characteristicValue;
  Stream<BondStateChange>? _bondState;
  Stream<MtuChange>? _mtu;

  /// Start scanning. Takes [ScanSettings] as an input.
  ///
  /// [serviceUuids] limits the scan to peripherals advertising at least one of
  /// those services, given in the 16 bit (`'180d'`), 32 bit or 128 bit form. It
  /// is what iOS needs to report anything from a scan while the app is in the
  /// background: without it Core Bluetooth reports nothing there, whatever the
  /// `bluetooth-central` background mode says. On Windows the match is made in
  /// the plugin rather than by the radio.
  ///
  /// On Android a running scan is stopped before the new one starts, and a
  /// start Android would ignore, the sixth within 30 seconds, throws a
  /// [PlatformException] with code `scanThrottled` whose details are the
  /// milliseconds to wait.
  ///
  /// On Android it asks for the missing permissions first, and when Bluetooth
  /// is off it shows the system dialog asking to turn it on, answering
  /// [CentralBluetoothState.turnedOff] if the user declines. Without an
  /// activity, as in a background service, nothing is asked.
  Future<CentralBluetoothState> start({
    ScanSettings? scanSettings,
    List<String>? serviceUuids,
  }) async {
    final settings = (scanSettings ?? ScanSettings()).toJson();
    settings['enableTimingStats'] = enableTimingStats;

    if (serviceUuids != null && serviceUuids.isNotEmpty) {
      if (serviceUuids.any((uuid) => uuid.trim().isEmpty)) {
        throw ArgumentError('A scan service uuid cannot be empty.');
      }
      settings['serviceUuids'] = serviceUuids;
    }

    if (hostIsWindows) {
      try {
        await _platform.invokeMethod('start', settings);
      } on PlatformException catch (e) {
        if (e.code == 'unsupported') return CentralBluetoothState.unsupported;
        debugPrint('$tag platform exception: $e');
        return CentralBluetoothState.turnedOff;
      }
      return CentralBluetoothState.ready;
    }
    final response = await _platform.invokeMethod<int>('start', settings);
    return response == null
        ? CentralBluetoothState.unknown
        : CentralBluetoothState.values[response];
  }

  /// Stop advertising
  Future<CentralBluetoothState> stop() async {
    if (hostIsWindows) {
      await _platform.invokeMethod<bool>('stop');
      return CentralBluetoothState.ready;
    }
    final response = await _platform.invokeMethod<int>('stop');
    return response == null
        ? CentralBluetoothState.unknown
        : CentralBluetoothState.values[response];
  }

  /// Returns `true` if advertising over BLE is supported
  Future<bool> get isSupported async =>
      await _platform.invokeMethod<bool>('isSupported') ?? false;

  /// Returns `true` if Bluetooth is powered on
  Future<bool> get isBluetoothOn async =>
      await _platform.invokeMethod<bool>('isBluetoothOn') ?? false;

  /// Enable Bluetooth
  Future<bool> enableBluetooth({bool askUser = true}) async {
    return await _platform.invokeMethod<bool>(
          'enableBluetooth',
          askUser,
        ) ??
        false;
  }

  /// Request Bluetooth permissions
  Future<CentralBluetoothState> requestPermission() async {
    final response = await _platform.invokeMethod<int>(
      'requestPermission',
    );
    return response == null
        ? CentralBluetoothState.unknown
        : CentralBluetoothState.values[response];
  }

  /// Check if Bluetooth permissions are granted
  Future<CentralBluetoothState> hasPermission() async {
    final response = await _platform.invokeMethod<int>('hasPermission');
    return response == null
        ? CentralBluetoothState.unknown
        : CentralBluetoothState.values[response];
  }

  /// Open Bluetooth settings
  Future<void> openBluetoothSettings() async {
    await _platform.invokeMethod('openBluetoothSettings');
  }

  /// Open app settings
  Future<void> openAppSettings() async {
    await _platform.invokeMethod('openAppSettings');
  }

  /// Returns Stream of MTU updates.
  Stream<ScanResult> get onScanResult {
    _syncStreams();
    _scanResultTransformer ??= StreamTransformer.fromHandlers(
      handleData: handleData,
    );
    _scanResult ??= _scanResults.transform(_scanResultTransformer!);

    return _scanResult!;
  }

  /// Returns Stream of scan failures, as Android `SCAN_FAILED_*` codes.
  ///
  /// On Windows a scan the radio ends by itself, because Bluetooth turned off
  /// for example, is reported as `SCAN_FAILED_INTERNAL_ERROR` (3).
  Stream<int>? get onScanError {
    _syncStreams();
    if (!hostIsAndroid && !hostIsWindows) return null;
    _scanResultTransformer ??= StreamTransformer.fromHandlers(
      handleData: handleData,
    );
    return _scanError ??= _platform.events('scan_error').map(
          (dynamic event) => event as int,
        );
  }

  /// Returns Stream of state.
  ///
  /// After listening to this Stream,
  /// you'll be notified about changes in peripheral state.
  Stream<CentralState> get onCentralStateChanged {
    _syncStreams();
    return _centralState ??= _replayLastState(
      _platform.events('ble_state_changed').map(
            (dynamic event) => CentralState.values[event as int],
          ),
    );
  }

  /// [source], which the platform tells the current state only when its first
  /// listener arrives, with that state repeated to every later listener.
  static Stream<CentralState> _replayLastState(Stream<CentralState> source) {
    CentralState? last;
    var listeners = 0;
    final shared = source.map((state) => last = state);
    return Stream<CentralState>.multi(
      (controller) {
        final current = last;
        if (listeners > 0 && current != null) controller.add(current);
        listeners++;
        final subscription = shared.listen(
          controller.add,
          onError: controller.addError,
          onDone: controller.close,
        );
        controller
          ..onPause = subscription.pause
          ..onResume = subscription.resume
          ..onCancel = () {
            // The platform tells the next first listener afresh.
            if (--listeners == 0) last = null;
            return subscription.cancel();
          };
      },
      isBroadcast: true,
    );
  }

  /// Former name of [onCentralStateChanged].
  @Deprecated(
    'Renamed to onCentralStateChanged, this package is central mode. '
    'Will be removed in the next breaking release.',
  )
  Stream<CentralState> get onPeripheralStateChanged => onCentralStateChanged;

  /// Returns Stream of MTU updates.
  Stream<dynamic> get onRawScanResult {
    _syncStreams();
    return _scanResults;
  }

  Stream<Object?> get _scanResults =>
      _rawScanResult ??= _platform.events('scan_result');

  /// Returns Stream of connection state changes.
  ///
  /// The stream emits maps with 'address' and 'state' keys.
  Stream<ConnectionStateChange> get onConnectionStateChanged {
    _syncStreams();
    _connectionState ??= _platform.events('connection_state').map(
          (dynamic event) => ConnectionStateChange.fromPlatform(
            event as Map<Object?, Object?>,
          ),
        );
    return _connectionState!;
  }

  /// Returns a Stream of pairing state changes.
  ///
  /// Emits whenever this device starts pairing with a peripheral, finishes, or
  /// loses the pairing. Android, Windows and Linux; Core Bluetooth has no
  /// pairing API, so nothing is ever published here on Apple.
  Stream<BondStateChange> get onBondStateChanged {
    _syncStreams();
    _bondState ??= _platform.events('bond_state').map(
          (dynamic event) =>
              BondStateChange.fromPlatform(event as Map<Object?, Object?>),
        );
    return _bondState!;
  }

  /// Emits whenever a connection's MTU changes, whether this app asked for it
  /// with [requestMtu] or the platform negotiated it on its own, as Windows
  /// does after connecting. Android, Windows and Linux; Core Bluetooth
  /// reports no such change, so nothing is ever published here on Apple.
  Stream<MtuChange> get onMtuChanged {
    _syncStreams();
    return _mtu ??= _platform.events('mtu_changed').map(
          (dynamic event) =>
              MtuChange.fromPlatform(event as Map<Object?, Object?>),
        );
  }

  /// Returns Stream of characteristic value notifications.
  ///
  /// The stream emits maps with characteristic data and values.
  Stream<CharacteristicValue> get onCharacteristicValueChanged {
    _syncStreams();
    _characteristicValue ??= _platform.events('characteristic_value').map(
          (dynamic event) => CharacteristicValue.fromPlatform(
            event as Map<Object?, Object?>,
          ),
        );
    return _characteristicValue!;
  }

  /// Shows the browser's device picker and returns the device the user
  /// picked, or null when the picker was closed. Web only, where pages cannot
  /// scan; other platforms throw a [PlatformException] with code
  /// `unsupported`. It needs a user gesture, such as a button press. Without
  /// a Bluetooth adapter it throws a [PlatformException] with code
  /// `REQUEST_DEVICE_ERROR`.
  ///
  /// The picker lists devices advertising one of [services], or whose name
  /// starts with [namePrefix], or every device with [acceptAllDevices]. Only
  /// [services] and [optionalServices] can be used once connected. The
  /// returned address is an id the browser keeps for this site.
  Future<BluetoothDevice?> requestDevice({
    List<String> services = const [],
    List<String> optionalServices = const [],
    String? namePrefix,
    bool acceptAllDevices = false,
  }) async {
    if (!kIsWeb) {
      throw PlatformException(
        code: 'unsupported',
        message: 'requestDevice is only needed on the web; scan instead',
      );
    }
    final picked = await _platform.invokeMethod<Map<Object?, Object?>>(
      'requestDevice',
      {
        'services': services,
        'optionalServices': optionalServices,
        'namePrefix': namePrefix,
        'acceptAllDevices': acceptAllDevices,
      },
    );
    if (picked == null) return null;
    return BluetoothDevice(
      address: picked['address']! as String,
      name: picked['name'] as String?,
    );
  }

  // Connection Management

  /// Connect to a Bluetooth device.
  ///
  /// [address] The device address to connect to
  /// [autoConnect] Whether to automatically connect when device is available
  /// [timeout] Connection timeout in seconds (default: 15)
  ///
  /// Windows ignores [timeout]. It has no explicit connect to give up on: the
  /// radio is asked to hold the link open and keeps trying until [disconnect].
  Future<void> connect({
    required String address,
    bool autoConnect = false,
    int timeout = 15,
  }) async {
    await _platform.invokeMethod('connect', {
      'address': address,
      'autoConnect': autoConnect,
      'timeout': timeout,
    });
  }

  /// Disconnect from a Bluetooth device.
  ///
  /// [address] The device address to disconnect from
  Future<void> disconnect(String address) async {
    await _platform.invokeMethod('disconnect', {'address': address});
  }

  /// Get the current connection state of a device.
  ///
  /// [address] The device address
  /// Returns the [GattConnectionState] of the device
  Future<GattConnectionState> getConnectionState(String address) async {
    final response = await _platform.invokeMethod<int>(
      'getConnectionState',
      {'address': address},
    );
    return response == null
        ? GattConnectionState.disconnected
        : GattConnectionState.values[response];
  }

  // Service Discovery

  /// Discover GATT services on a connected device.
  ///
  /// [address] The device address
  /// Returns a list of [GattService] discovered
  Future<List<GattService>> discoverServices(String address) async {
    final response = await _platform.invokeMethod<List<Object?>>(
      'discoverServices',
      {'address': address},
    );
    if (response == null) return [];
    return response
        .map(
          (e) => GattService.fromJson(
            Map<String, dynamic>.from(e! as Map),
          ),
        )
        .toList();
  }

  // Characteristic Operations

  /// Read the value of a characteristic.
  ///
  /// [address] The device address
  /// [serviceUuid] The service UUID
  /// [characteristicUuid] The characteristic UUID
  /// Returns the characteristic value as [Uint8List]
  Future<Uint8List> readCharacteristic({
    required String address,
    required String serviceUuid,
    required String characteristicUuid,
  }) async {
    final response = await _platform.invokeMethod<List<Object?>>(
      'readCharacteristic',
      {
        'address': address,
        'serviceUuid': serviceUuid,
        'characteristicUuid': characteristicUuid,
      },
    );
    if (response == null) return Uint8List(0);
    return Uint8List.fromList(response.cast<int>());
  }

  /// Write a value to a characteristic.
  ///
  /// [address] The device address
  /// [serviceUuid] The service UUID
  /// [characteristicUuid] The characteristic UUID
  /// [value] The value to write
  /// [withoutResponse] Whether to write without response
  Future<void> writeCharacteristic({
    required String address,
    required String serviceUuid,
    required String characteristicUuid,
    required Uint8List value,
    bool withoutResponse = false,
  }) async {
    await _platform.invokeMethod('writeCharacteristic', {
      'address': address,
      'serviceUuid': serviceUuid,
      'characteristicUuid': characteristicUuid,
      'value': value,
      'withoutResponse': withoutResponse,
    });
  }

  /// Enable or disable notifications on a characteristic.
  ///
  /// [address] The device address
  /// [serviceUuid] The service UUID
  /// [characteristicUuid] The characteristic UUID
  /// [enable] Whether to enable or disable notifications
  Future<void> setCharacteristicNotification({
    required String address,
    required String serviceUuid,
    required String characteristicUuid,
    required bool enable,
  }) async {
    await _platform.invokeMethod('setCharacteristicNotification', {
      'address': address,
      'serviceUuid': serviceUuid,
      'characteristicUuid': characteristicUuid,
      'enable': enable,
    });
  }

  // Descriptor Operations

  /// Read the value of a descriptor.
  ///
  /// [address] The device address
  /// [serviceUuid] The service UUID
  /// [characteristicUuid] The characteristic UUID
  /// [descriptorUuid] The descriptor UUID
  /// Returns the descriptor value as [Uint8List]
  Future<Uint8List> readDescriptor({
    required String address,
    required String serviceUuid,
    required String characteristicUuid,
    required String descriptorUuid,
  }) async {
    final response = await _platform.invokeMethod<List<Object?>>(
      'readDescriptor',
      {
        'address': address,
        'serviceUuid': serviceUuid,
        'characteristicUuid': characteristicUuid,
        'descriptorUuid': descriptorUuid,
      },
    );
    if (response == null) return Uint8List(0);
    return Uint8List.fromList(response.cast<int>());
  }

  /// Write a value to a descriptor.
  ///
  /// [address] The device address
  /// [serviceUuid] The service UUID
  /// [characteristicUuid] The characteristic UUID
  /// [descriptorUuid] The descriptor UUID
  /// [value] The value to write
  Future<void> writeDescriptor({
    required String address,
    required String serviceUuid,
    required String characteristicUuid,
    required String descriptorUuid,
    required Uint8List value,
  }) async {
    await _platform.invokeMethod('writeDescriptor', {
      'address': address,
      'serviceUuid': serviceUuid,
      'characteristicUuid': characteristicUuid,
      'descriptorUuid': descriptorUuid,
      'value': value,
    });
  }

  /// Request a specific MTU size.
  ///
  /// [address] The device address
  /// [mtu] The requested MTU size
  /// Returns the negotiated MTU size
  ///
  /// On Apple and Windows [mtu] is ignored: the radio negotiates the size
  /// itself, and the one it settled on is what comes back. Windows waits up to
  /// a second for that negotiation after connecting.
  Future<int> requestMtu({
    required String address,
    required int mtu,
  }) async {
    final response = await _platform.invokeMethod<int>(
      'requestMtu',
      {
        'address': address,
        'mtu': mtu,
      },
    );
    return response ?? 23; // Default MTU
  }

  /// Read the RSSI of a connected device.
  ///
  /// Android and Apple; Windows and Linux throw a [PlatformException] with
  /// code `unsupported`.
  ///
  /// [address] The device address
  /// Returns the RSSI value
  Future<int> readRssi(String address) async {
    final response = await _platform.invokeMethod<int>(
      'readRssi',
      {'address': address},
    );
    return response ?? 0;
  }

  // Pairing

  /// Starts pairing with a peripheral.
  ///
  /// Returns as soon as the request is in; the outcome arrives on
  /// [onBondStateChanged], since pairing usually needs the user to confirm it.
  ///
  /// Android, Windows and Linux. Linux pairs through the agent BlueZ already
  /// has. Windows accepts only the ceremony that needs no
  /// passkey; one that asks for anything else is refused, and the refusal
  /// arrives on [onBondStateChanged] as [BondState.none]. Apple throws a
  /// [PlatformException] with code `unsupported`; Core Bluetooth pairs on its
  /// own when a peripheral asks for it.
  Future<void> createBond(String address) async {
    await _platform.invokeMethod('createBond', {'address': address});
  }

  /// Removes the pairing with a peripheral.
  ///
  /// Android, Windows and Linux. On Android it uses a hidden platform API, so
  /// it may fail on some devices. Linux forgets the peripheral with it. Apple
  /// throws a [PlatformException] with code `unsupported`.
  Future<void> removeBond(String address) async {
    await _platform.invokeMethod('removeBond', {'address': address});
  }

  /// Whether this device is paired with a peripheral.
  ///
  /// Android and Windows; Windows never reports [BondState.bonding]. Apple
  /// throws a [PlatformException] with code `unsupported`.
  Future<BondState> getBondState(String address) async {
    final response = await _platform.invokeMethod<int>(
      'getBondState',
      {'address': address},
    );
    return BondState.fromValue(response ?? BondState.none.value);
  }

  // Connection tuning

  /// Asks for a connection interval suited to [priority].
  ///
  /// A shorter interval means lower latency and higher throughput at the cost
  /// of power. The peripheral has the final say.
  ///
  /// Android, and Windows 11 or later, where the request lasts until the next
  /// one or until the connection closes. Apple and Windows 10 throw a
  /// [PlatformException] with code `unsupported`.
  Future<void> requestConnectionPriority({
    required String address,
    required ConnectionPriority priority,
  }) async {
    await _platform.invokeMethod('requestConnectionPriority', {
      'address': address,
      'priority': priority.value,
    });
  }

  /// The physical layer the connection is running on.
  ///
  /// Android 8.0 and above only.
  Future<({GattPhy tx, GattPhy rx})> readPhy(String address) async {
    final response = await _platform.invokeMethod<Map<Object?, Object?>>(
      'readPhy',
      {'address': address},
    );
    return (
      tx: GattPhy.fromValue(response?['txPhy'] as int? ?? GattPhy.le1M.value),
      rx: GattPhy.fromValue(response?['rxPhy'] as int? ?? GattPhy.le1M.value),
    );
  }

  /// Asks to move the connection onto [txPhy] and [rxPhy].
  ///
  /// [phyOption] only applies to [GattPhy.leCoded]. Returns as soon as the
  /// request is in; read it back with [readPhy] to see what was agreed, since
  /// the peripheral and the controller both have a say. Android 8.0 and above
  /// only.
  Future<void> setPreferredPhy({
    required String address,
    required GattPhy txPhy,
    required GattPhy rxPhy,
    PhyOption phyOption = PhyOption.noPreferred,
  }) async {
    await _platform.invokeMethod('setPreferredPhy', {
      'address': address,
      'txPhy': txPhy.value,
      'rxPhy': rxPhy.value,
      'phyOptions': phyOption.value,
    });
  }

  // Reliable write

  /// Opens a reliable write transaction.
  ///
  /// Writes made after this are queued on the peripheral and echoed back for
  /// verification rather than applied, until [executeReliableWrite] commits
  /// them or [abortReliableWrite] drops them. Android only; Apple and Windows
  /// throw a [PlatformException] with code `unsupported`.
  Future<void> beginReliableWrite(String address) async {
    await _platform.invokeMethod(
      'beginReliableWrite',
      {'address': address},
    );
  }

  /// Commits the writes queued since [beginReliableWrite]. Android only; Apple
  /// and Windows throw a [PlatformException] with code `unsupported`.
  Future<void> executeReliableWrite(String address) async {
    await _platform.invokeMethod(
      'executeReliableWrite',
      {'address': address},
    );
  }

  /// Drops the writes queued since [beginReliableWrite]. Android only; Apple
  /// and Windows throw a [PlatformException] with code `unsupported`.
  Future<void> abortReliableWrite(String address) async {
    await _platform.invokeMethod(
      'abortReliableWrite',
      {'address': address},
    );
  }

  /// Parses the received data.
  void handleData(dynamic data, EventSink<ScanResult> sink) {
    ScanResult? result;

    if (hostIsApple || hostIsWindows) {
      final raw = Map<String, dynamic>.from(data as Map);

      // Safely extract manufacturer data
      // Safe conversion of manufacturerSpecificData to Uint8List
      Uint8List? manufacturerIdAndData;
      final dynamic mData = raw['manufacturerSpecificData'];
      if (mData is Uint8List) {
        manufacturerIdAndData = mData;
      } else if (mData is List) {
        manufacturerIdAndData = Uint8List.fromList(mData.cast<int>());
      }

      if (hostIsWindows) {
        final manufacturerId = raw['manufacturerId'] as int?;
        if (manufacturerId != null && manufacturerIdAndData != null) {
          final b = BytesBuilder();
          final l1 = Uint8List(2)..buffer.asInt16List()[0] = manufacturerId;
          b
            ..add(l1)
            ..add(manufacturerIdAndData);
          manufacturerIdAndData = b.toBytes();
        }
      }

      var manufacturerSpecificData = <String, dynamic>{};
      if (manufacturerIdAndData != null && manufacturerIdAndData.length >= 3) {
        final id = manufacturerIdAndData[0] | (manufacturerIdAndData[1] << 8);
        final value = manufacturerIdAndData.sublist(2);
        manufacturerSpecificData = {id.toString(): value};
      }

      raw['scanRecord'] = {
        'deviceName': raw['deviceName'],
        'manufacturerSpecificData':
            manufacturerSpecificData.isEmpty ? null : manufacturerSpecificData,
        'serviceData': raw['serviceData'] ?? <String, dynamic>{},
        'serviceUuids': raw['serviceUuids'] ?? <String>[],
      };

      raw['device'] = {'address': raw['address'] ?? ''};

      result = ScanResult.fromPlatform(raw);
    } else {
      result = ScanResult.fromPlatform(data as Map<Object?, Object?>);
    }

    sink.add(result);
  }
}

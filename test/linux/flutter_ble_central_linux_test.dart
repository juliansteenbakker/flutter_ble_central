// package:dbus authenticates to the bus with the Unix user id, which only
// works on Linux.
@TestOn('linux')
library;

import 'package:flutter/services.dart';
import 'package:flutter_ble_central/flutter_ble_central.dart';
import 'package:flutter_test/flutter_test.dart';

import 'mock_bluez.dart';

const _address = 'C0:FF:EE:00:00:01';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late MockBlueZ bluez;
  late FlutterBleCentralLinux linux;
  final ble = FlutterBleCentral();

  setUp(() async {
    bluez = await MockBlueZ.start([_address]);
    linux = FlutterBleCentralLinux(bus: bluez.connect());
    BleCentralPlatform.instance = linux;
  });

  tearDown(() async {
    await linux.close();
    await bluez.close();
  });

  Future<void> connected() async {
    final states = ble.onConnectionStateChanged
        .where((e) => e.address == _address)
        .map((e) => e.state)
        .take(2)
        .toList();
    await ble.connect(address: _address);
    expect(
      await states,
      [GattConnectionState.connecting, GattConnectionState.connected],
    );
  }

  test('reports the adapter', () async {
    expect(await ble.isSupported, isTrue);
    expect(await ble.isBluetoothOn, isTrue);
    expect(await ble.hasPermission(), CentralBluetoothState.granted);
  });

  test('scans for peripherals with a service', () async {
    final result = ble.onScanResult.first;
    expect(
      await ble.start(serviceUuids: ['ffe0']),
      CentralBluetoothState.ready,
    );

    final found = await result.timeout(const Duration(seconds: 5));
    expect(found.device?.address, _address);
    expect(found.rssi, -42);
    expect(found.scanRecord?.deviceName, 'Echo');
    expect(found.scanRecord?.serviceUuids, [echoService]);
    expect(found.scanRecord?.manufacturerSpecificData, {
      0x59: Uint8List.fromList([1, 2, 3]),
    });

    await ble.stop();
    expect(bluez.discovering, isFalse);
  });

  test('connects to a peripheral it has not seen and discovers it', () async {
    final mtu = ble.onMtuChanged.first;
    await connected();

    final services = await ble.discoverServices(_address);
    final service = services.single;
    expect(service.uuid, echoService);
    final characteristic = service.characteristics!.single;
    expect(characteristic.uuid, echoCharacteristic);
    expect(characteristic.properties.notify, isTrue);
    expect(characteristic.properties.writeWithoutResponse, isTrue);
    expect(characteristic.descriptors!.single.uuid, echoDescriptor);
    expect((await mtu).mtu, 247);
    expect(await ble.requestMtu(address: _address, mtu: 517), 247);
    expect(
      await ble.getConnectionState(_address),
      GattConnectionState.connected,
    );
  });

  test('reads, writes, and delivers each notification with its value',
      () async {
    await connected();
    await ble.discoverServices(_address);

    await ble.setCharacteristicNotification(
      address: _address,
      serviceUuid: 'ffe0',
      characteristicUuid: 'ffe1',
      enable: true,
    );
    final values = ble.onCharacteristicValueChanged
        .map((e) => e.value.toList())
        .take(2)
        .toList();
    await ble.writeCharacteristic(
      address: _address,
      serviceUuid: 'ffe0',
      characteristicUuid: 'ffe1',
      value: Uint8List.fromList([7, 8]),
      withoutResponse: true,
    );
    expect(await values.timeout(const Duration(seconds: 5)), [
      [7, 8],
      [8, 9],
    ]);

    expect(
      await ble.readCharacteristic(
        address: _address,
        serviceUuid: 'ffe0',
        characteristicUuid: 'ffe1',
      ),
      [7, 8],
    );
    expect(
      String.fromCharCodes(
        await ble.readDescriptor(
          address: _address,
          serviceUuid: 'ffe0',
          characteristicUuid: 'ffe1',
          descriptorUuid: '2901',
        ),
      ),
      'Echo',
    );
  });

  test('reports a link the peripheral drops', () async {
    await connected();
    final dropped = ble.onConnectionStateChanged.first;

    await bluez.dropLink(_address);

    expect((await dropped).state, GattConnectionState.disconnected);
  });

  test('keeps following a peripheral after its link drops', () async {
    await connected();
    final dropped = ble.onConnectionStateChanged.first;
    await bluez.dropLink(_address);
    expect((await dropped).state, GattConnectionState.disconnected);
    await expectLater(
      ble.discoverServices(_address),
      throwsA(
        isA<PlatformException>()
            .having((e) => e.code, 'code', 'SERVICE_DISCOVERY_ERROR'),
      ),
    );

    // BlueZ reconnects a trusted peripheral on its own.
    final back = ble.onConnectionStateChanged.first;
    await bluez.restoreLink(_address);
    expect(
      (await back.timeout(const Duration(seconds: 5))).state,
      GattConnectionState.connected,
    );
    expect(await ble.discoverServices(_address), hasLength(1));
  });

  test('connects again after BlueZ removes the device', () async {
    await connected();
    var dropped = ble.onConnectionStateChanged.first;
    await bluez.removeDevice(_address);
    expect((await dropped).state, GattConnectionState.disconnected);

    await connected();
    expect(await ble.discoverServices(_address), hasLength(1));
    dropped = ble.onConnectionStateChanged.first;
    await bluez.dropLink(_address);
    expect((await dropped).state, GattConnectionState.disconnected);
  });

  test('lets a second connect wait for the first', () async {
    // Seen once, so neither connect has to scan.
    final seen = ble.onScanResult.first;
    await ble.start();
    await seen;
    await ble.stop();
    bluez.connectDelay = const Duration(milliseconds: 200);

    final up = ble.onConnectionStateChanged
        .firstWhere((e) => e.state == GattConnectionState.connected);
    await Future.wait([
      ble.connect(address: _address),
      ble.connect(address: _address),
    ]);

    await up.timeout(const Duration(seconds: 5));
    expect(await ble.discoverServices(_address), hasLength(1));
  });

  test('cancels a connect that is still running', () async {
    final cancelled = throwsA(
      isA<PlatformException>()
          .having((e) => e.code, 'code', 'CONNECTION_ERROR'),
    );

    // Still looking for the peripheral.
    bluez.discoveryDelay = const Duration(milliseconds: 300);
    var connecting = ble.connect(address: _address);
    while (!bluez.discovering) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await ble.disconnect(_address);
    await expectLater(connecting, cancelled);
    expect(bluez.isConnected(_address), isFalse);

    // Waiting for BlueZ to connect.
    bluez.connectDelay = const Duration(milliseconds: 300);
    final pending = ble.onConnectionStateChanged
        .firstWhere((e) => e.state == GattConnectionState.connecting);
    connecting = ble.connect(address: _address);
    await pending;
    await ble.disconnect(_address);
    await expectLater(connecting, cancelled);
    expect(bluez.isConnected(_address), isFalse);
  });

  test('waits for services while the connect is still running', () async {
    final seen = ble.onScanResult.first;
    await ble.start();
    await seen;
    await ble.stop();
    bluez.connectDelay = const Duration(milliseconds: 300);

    final pending = ble.onConnectionStateChanged
        .firstWhere((e) => e.state == GattConnectionState.connecting);
    final connecting = ble.connect(address: _address);
    await pending;
    final services = ble.discoverServices(_address);
    await bluez.advertise(_address);
    await connecting;
    expect(await services, hasLength(1));
  });

  test('leaves a peripheral it did not connect alone', () async {
    final seen = ble.onScanResult.first;
    await ble.start();
    await seen;
    await ble.stop();
    // Connected by someone else, such as the desktop's Bluetooth settings.
    await bluez.restoreLink(_address);
    while (await ble.getConnectionState(_address) !=
        GattConnectionState.connected) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }

    await ble.disconnect(_address);
    expect(bluez.isConnected(_address), isTrue);
  });

  test('fails service discovery without a link', () async {
    final failed = throwsA(
      isA<PlatformException>()
          .having((e) => e.code, 'code', 'SERVICE_DISCOVERY_ERROR'),
    );
    await expectLater(ble.discoverServices(_address), failed);

    bluez.resolveServices = false;
    await connected();
    final discovery = expectLater(
      ble.discoverServices(_address).timeout(const Duration(seconds: 5)),
      failed,
    );
    await bluez.dropLink(_address);
    await discovery;
  });

  test('pairs and forgets a peripheral', () async {
    await connected();
    final bonds = ble.onBondStateChanged.map((e) => e.state).take(3).toList();

    await ble.createBond(_address);
    expect(await ble.getBondState(_address), BondState.bonded);
    await ble.removeBond(_address);

    expect(await bonds, [BondState.bonding, BondState.bonded, BondState.none]);
  });

  test('refuses what BlueZ does not offer', () async {
    await connected();
    await expectLater(
      ble.requestConnectionPriority(
        address: _address,
        priority: ConnectionPriority.high,
      ),
      throwsA(
        isA<PlatformException>().having((e) => e.code, 'code', 'unsupported'),
      ),
    );
  });
}

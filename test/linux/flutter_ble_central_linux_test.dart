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

  group('shares discovery between a scan and a connect', () {
    const missing = 'C0:FF:EE:00:00:99';
    final notFound = throwsA(
      isA<PlatformException>()
          .having((e) => e.code, 'code', 'CONNECTION_ERROR'),
    );

    test('when the scan starts during the connect', () async {
      final connect = expectLater(
        ble.connect(address: missing, timeout: 1),
        notFound,
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(await ble.start(), CentralBluetoothState.ready);
      await connect;

      expect(bluez.discovering, isTrue);
      await ble.stop();
      expect(bluez.discovering, isFalse);
    });

    test('when the connect starts during the scan', () async {
      await ble.start();
      await expectLater(ble.connect(address: missing, timeout: 1), notFound);

      expect(bluez.discovering, isTrue);
      await ble.stop();
      expect(bluez.discovering, isFalse);
    });

    test('after the adapter ended it', () async {
      await ble.start();
      await bluez.interruptDiscovery();
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final connect = expectLater(
        ble.connect(address: missing, timeout: 1),
        notFound,
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(bluez.discovering, isTrue);
      await connect;
    });

    test('after the adapter was turned off', () async {
      await ble.start();
      await bluez.powerCycle();
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final connect = expectLater(
        ble.connect(address: missing, timeout: 1),
        notFound,
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(bluez.discovering, isTrue);
      await connect;
    });

    const other = '0000ffff-0000-1000-8000-00805f9b34fb';

    test('when a filtered scan starts during the connect', () async {
      final connect = expectLater(
        ble.connect(address: missing, timeout: 1),
        notFound,
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await ble.start(serviceUuids: [other]);
      expect(bluez.filterUuids, isNull);
      await connect;
      expect(bluez.filterUuids, [other]);
    });

    test('while the scan looks for other services', () async {
      final results = <ScanResult>[];
      final subscription = ble.onScanResult.listen(results.add);
      addTearDown(subscription.cancel);
      await ble.start(serviceUuids: [other]);
      expect(bluez.filterUuids, [other]);

      await connected();
      expect(bluez.filterUuids, [other]);
      expect(results, isEmpty);
    });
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

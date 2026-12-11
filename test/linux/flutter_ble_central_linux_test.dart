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

  test('pairs and forgets a peripheral', () async {
    await connected();
    final bonds = ble.onBondStateChanged.map((e) => e.state).take(3).toList();

    await ble.createBond(_address);
    expect(await ble.getBondState(_address), BondState.bonded);
    await ble.removeBond(_address);

    expect(await bonds, [BondState.bonding, BondState.bonded, BondState.none]);
  });

  test('reports failures with the code of the call', () async {
    Matcher fails(String code) => throwsA(
          isA<PlatformException>().having((e) => e.code, 'code', code),
        );

    await expectLater(
      ble.discoverServices(_address),
      fails('SERVICE_DISCOVERY_ERROR'),
    );
    await expectLater(
      ble.readCharacteristic(
        address: _address,
        serviceUuid: 'ffe0',
        characteristicUuid: 'ffe1',
      ),
      fails('READ_ERROR'),
    );
    await expectLater(ble.readRssi(_address), fails('RSSI_ERROR'));

    await connected();
    await expectLater(
      ble.readDescriptor(
        address: _address,
        serviceUuid: 'ffe0',
        characteristicUuid: 'ffe1',
        descriptorUuid: '2901',
      ),
      fails('READ_DESCRIPTOR_ERROR'),
    );
    await expectLater(
      ble.writeDescriptor(
        address: _address,
        serviceUuid: 'ffe0',
        characteristicUuid: 'ffe1',
        descriptorUuid: '2901',
        value: Uint8List(1),
      ),
      fails('WRITE_DESCRIPTOR_ERROR'),
    );
    await expectLater(
      ble.setCharacteristicNotification(
        address: _address,
        serviceUuid: 'ffe0',
        characteristicUuid: 'ffe1',
        enable: true,
      ),
      fails('NOTIFICATION_ERROR'),
    );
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

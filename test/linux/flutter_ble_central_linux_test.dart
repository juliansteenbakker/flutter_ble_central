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

  test('reports the state to a listener that asks nothing', () async {
    expect(
      await ble.onCentralStateChanged.first.timeout(const Duration(seconds: 5)),
      CentralState.idle,
    );
  });

  test('tries BlueZ again after it was not there', () async {
    final late = await MockBlueZ.start([_address], running: false);
    final linux = FlutterBleCentralLinux(bus: late.connect());
    addTearDown(() async {
      await linux.close();
      await late.close();
    });

    expect(
      await linux.events('ble_state_changed').first,
      CentralState.unknown.index,
    );
    expect(await linux.invokeMethod<bool>('isSupported'), isFalse);
    await late.run();
    expect(await linux.invokeMethod<bool>('isSupported'), isTrue);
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

  test('subscribes again before BlueZ has renewed the subscription', () async {
    Future<void> subscribe() => ble.setCharacteristicNotification(
          address: _address,
          serviceUuid: 'ffe0',
          characteristicUuid: 'ffe1',
          enable: true,
        );

    await connected();
    await ble.discoverServices(_address);
    await subscribe();
    final dropped = ble.onConnectionStateChanged.first;
    await bluez.dropLink(_address);
    await dropped;

    // Connected, but the services and the subscription are not back yet.
    bluez.resolveServices = false;
    await connected();
    await subscribe();
    await bluez.resolve(_address);

    final value = ble.onCharacteristicValueChanged.first;
    await ble.writeCharacteristic(
      address: _address,
      serviceUuid: 'ffe0',
      characteristicUuid: 'ffe1',
      value: Uint8List.fromList([5]),
      withoutResponse: true,
    );
    expect((await value.timeout(const Duration(seconds: 5))).value, [5]);
  });

  test('reports a link the peripheral drops', () async {
    await connected();
    final dropped = ble.onConnectionStateChanged.first;

    await bluez.dropLink(_address);

    expect((await dropped).state, GattConnectionState.disconnected);
  });

  test('reports the MTU in use', () async {
    await connected();
    await ble.discoverServices(_address);
    final changed = ble.onMtuChanged.first;
    await bluez.setMtu(_address, 185);

    // The change reaches the plugin as a signal, so it is not there at once.
    var mtu = 0;
    for (var i = 0; i < 100 && mtu != 185; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      mtu = await ble.requestMtu(address: _address, mtu: 517);
    }
    expect(mtu, 185);
    expect((await changed).mtu, 185);

    final dropped = ble.onConnectionStateChanged.first;
    await bluez.dropLink(_address);
    await dropped;
    await expectLater(
      ble.requestMtu(address: _address, mtu: 517),
      throwsA(
        isA<PlatformException>().having((e) => e.code, 'code', 'MTU_ERROR'),
      ),
    );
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
    final bonded =
        ble.onBondStateChanged.firstWhere((e) => e.state == BondState.bonded);

    await ble.createBond(_address);
    await bonded;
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
    await expectLater(
      ble.requestMtu(address: _address, mtu: 517),
      fails('MTU_ERROR'),
    );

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
    final unsupported = throwsA(
      isA<PlatformException>().having((e) => e.code, 'code', 'unsupported'),
    );
    await expectLater(
      ble.requestConnectionPriority(
        address: _address,
        priority: ConnectionPriority.high,
      ),
      unsupported,
    );
    await expectLater(ble.readRssi(_address), unsupported);
  });
}

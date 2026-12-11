@TestOn('browser')
library;

import 'dart:js_interop';

import 'package:flutter/services.dart';
import 'package:flutter_ble_central/flutter_ble_central.dart';
import 'package:flutter_ble_central/src/web/flutter_ble_central_web_platform.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_web_bluetooth.dart';

void main() {
  late FakeWebBluetooth bluetooth;
  final ble = FlutterBleCentral();

  setUp(() {
    bluetooth = FakeWebBluetooth();
    BleCentralPlatform.instance =
        BleCentralWebPlatform(bluetooth: bluetooth.js);
  });

  Future<String> pickAndConnect() async {
    final device = await ble.requestDevice(services: ['ffe0']);
    final states =
        ble.onConnectionStateChanged.map((e) => e.state).take(2).toList();
    await ble.connect(address: device!.address);
    expect(
      await states,
      [GattConnectionState.connecting, GattConnectionState.connected],
    );
    await ble.discoverServices(device.address);
    return device.address;
  }

  test('reports Web Bluetooth', () async {
    expect(await ble.isSupported, isTrue);
    expect(await ble.isBluetoothOn, isTrue);
  });

  test('picks a device by service, and none when the picker closes', () async {
    final device = await ble.requestDevice(
      services: ['ffe0'],
      optionalServices: ['180a'],
    );
    expect(device?.address, 'device-1');
    expect(device?.name, 'Echo');
    final options = bluetooth.lastOptions!;
    final filter =
        optionOf<JSArray<JSObject>>(options, 'filters')!.toDart.single;
    expect(
      optionOf<JSArray<JSString>>(filter, 'services')!
          .toDart
          .map((s) => s.toDart),
      [echoService],
    );
    expect(
      optionOf<JSArray<JSString>>(options, 'optionalServices')!
          .toDart
          .map((s) => s.toDart),
      [echoService, '0000180a-0000-1000-8000-00805f9b34fb'],
    );

    bluetooth.picks = false;
    expect(await ble.requestDevice(services: ['ffe0']), isNull);
  });

  test('reports an adapter disappearing and appearing', () async {
    final states = <CentralState>[];
    final subscription = ble.onCentralStateChanged.listen(states.add);
    await pumpEventQueue();

    bluetooth.hasAdapter = false;
    await pumpEventQueue();
    bluetooth.hasAdapter = true;
    await pumpEventQueue();

    expect(states, [
      CentralState.idle,
      CentralState.unsupported,
      CentralState.idle,
    ]);
    await subscription.cancel();
  });

  test('refuses to pick without an adapter', () async {
    bluetooth.hasAdapter = false;

    await expectLater(
      ble.requestDevice(services: ['ffe0']),
      throwsA(
        isA<PlatformException>()
            .having((e) => e.code, 'code', 'REQUEST_DEVICE_ERROR'),
      ),
    );
  });

  test('lists devices with any of the services or the name prefix', () async {
    await ble.requestDevice(services: ['ffe0', '180d'], namePrefix: 'Ec');

    final filters =
        optionOf<JSArray<JSObject>>(bluetooth.lastOptions!, 'filters')!.toDart;
    expect(filters, hasLength(3));
    expect(
      [
        for (final filter in filters.take(2))
          optionOf<JSArray<JSString>>(filter, 'services')!
              .toDart
              .map((s) => s.toDart)
              .toList(),
      ],
      [
        [echoService],
        ['0000180d-0000-1000-8000-00805f9b34fb'],
      ],
    );
    expect(optionOf<JSString>(filters.last, 'namePrefix')?.toDart, 'Ec');
    expect(optionOf<JSAny?>(filters.last, 'services'), isNull);
  });

  test('discovers, reads, writes and delivers every notification', () async {
    final address = await pickAndConnect();

    final services = await ble.discoverServices(address);
    final characteristic = services.single.characteristics!.single;
    expect(characteristic.uuid, echoCharacteristic);
    expect(characteristic.properties.notify, isTrue);
    expect(characteristic.descriptors!.single.uuid, echoDescriptor);

    await ble.setCharacteristicNotification(
      address: address,
      serviceUuid: 'ffe0',
      characteristicUuid: 'ffe1',
      enable: true,
    );
    final values = ble.onCharacteristicValueChanged
        .map((e) => e.value.toList())
        .take(2)
        .toList();
    await ble.writeCharacteristic(
      address: address,
      serviceUuid: 'ffe0',
      characteristicUuid: 'ffe1',
      value: Uint8List.fromList([7, 8]),
      withoutResponse: true,
    );
    expect(await values, [
      [7, 8],
      [8, 9],
    ]);

    expect(
      await ble.readCharacteristic(
        address: address,
        serviceUuid: 'ffe0',
        characteristicUuid: 'ffe1',
      ),
      [8, 9],
    );
    expect(
      String.fromCharCodes(
        await ble.readDescriptor(
          address: address,
          serviceUuid: 'ffe0',
          characteristicUuid: 'ffe1',
          descriptorUuid: '2901',
        ),
      ),
      'Echo',
    );
  });

  test('connects to a device picked before the page loaded', () async {
    await ble.connect(address: 'device-1');

    expect(
      await ble.getConnectionState('device-1'),
      GattConnectionState.connected,
    );
    expect(bluetooth.device.watching, isFalse);
  });

  test('gives up on a remembered device that does not advertise', () async {
    bluetooth.device.advertises = false;
    final states =
        ble.onConnectionStateChanged.map((e) => e.state).take(2).toList();

    await expectLater(
      ble.connect(address: 'device-1', timeout: 1),
      throwsA(
        isA<PlatformException>()
            .having((e) => e.code, 'code', 'CONNECTION_ERROR'),
      ),
    );
    expect(
      await states,
      [GattConnectionState.connecting, GattConnectionState.disconnected],
    );
    expect(bluetooth.device.watching, isFalse);
  });

  test('shares the timeout between the advertisement and the connect',
      () async {
    bluetooth.device.advertisementDelay = const Duration(milliseconds: 900);
    bluetooth.device.connects = false;
    final elapsed = Stopwatch()..start();

    await expectLater(
      ble.connect(address: 'device-1', timeout: 1),
      throwsA(
        isA<PlatformException>()
            .having((e) => e.code, 'code', 'CONNECTION_ERROR'),
      ),
    );
    expect(elapsed.elapsed, lessThan(const Duration(milliseconds: 1500)));
  });

  test('gives up connecting after the timeout', () async {
    final device = await ble.requestDevice(services: ['ffe0']);
    bluetooth.device.connects = false;
    final states = <GattConnectionState>[];
    final subscription =
        ble.onConnectionStateChanged.listen((e) => states.add(e.state));

    await expectLater(
      ble.connect(address: device!.address, timeout: 1),
      throwsA(
        isA<PlatformException>()
            .having((e) => e.code, 'code', 'CONNECTION_ERROR'),
      ),
    );
    await pumpEventQueue();
    expect(
      states,
      [GattConnectionState.connecting, GattConnectionState.disconnected],
    );
    await subscription.cancel();
  });

  test('reports an undiscovered attribute with the code of the operation',
      () async {
    final device = await ble.requestDevice(services: ['ffe0']);
    await ble.connect(address: device!.address);
    final address = device.address;

    Matcher code(String code) =>
        throwsA(isA<PlatformException>().having((e) => e.code, 'code', code));

    await expectLater(
      ble.readCharacteristic(
        address: address,
        serviceUuid: 'ffe0',
        characteristicUuid: 'ffe1',
      ),
      code('READ_ERROR'),
    );
    await expectLater(
      ble.setCharacteristicNotification(
        address: address,
        serviceUuid: 'ffe0',
        characteristicUuid: 'ffe1',
        enable: true,
      ),
      code('NOTIFICATION_ERROR'),
    );
    await expectLater(
      ble.readDescriptor(
        address: address,
        serviceUuid: 'ffe0',
        characteristicUuid: 'ffe1',
        descriptorUuid: '2901',
      ),
      code('READ_DESCRIPTOR_ERROR'),
    );
    await expectLater(
      ble.writeDescriptor(
        address: address,
        serviceUuid: 'ffe0',
        characteristicUuid: 'ffe1',
        descriptorUuid: '2901',
        value: Uint8List(1),
      ),
      code('WRITE_DESCRIPTOR_ERROR'),
    );
  });

  test('runs overlapping operations one after another', () async {
    final address = await pickAndConnect();

    await Future.wait([
      ble.writeCharacteristic(
        address: address,
        serviceUuid: 'ffe0',
        characteristicUuid: 'ffe1',
        value: Uint8List.fromList([3]),
      ),
      ble.readCharacteristic(
        address: address,
        serviceUuid: 'ffe0',
        characteristicUuid: 'ffe1',
      ),
      ble.readDescriptor(
        address: address,
        serviceUuid: 'ffe0',
        characteristicUuid: 'ffe1',
        descriptorUuid: '2901',
      ),
      ble.setCharacteristicNotification(
        address: address,
        serviceUuid: 'ffe0',
        characteristicUuid: 'ffe1',
        enable: true,
      ),
    ]);
  });

  test('keeps notifying after the services are discovered again', () async {
    final address = await pickAndConnect();
    await ble.setCharacteristicNotification(
      address: address,
      serviceUuid: 'ffe0',
      characteristicUuid: 'ffe1',
      enable: true,
    );
    await ble.discoverServices(address);

    final values = ble.onCharacteristicValueChanged
        .map((e) => e.value.toList())
        .take(2)
        .toList();
    await ble.writeCharacteristic(
      address: address,
      serviceUuid: 'ffe0',
      characteristicUuid: 'ffe1',
      value: Uint8List.fromList([1]),
    );
    expect(await values.timeout(const Duration(seconds: 2)), [
      [1],
      [2],
    ]);
  });

  test('keeps notifying when discovering again fails', () async {
    final address = await pickAndConnect();
    await ble.setCharacteristicNotification(
      address: address,
      serviceUuid: 'ffe0',
      characteristicUuid: 'ffe1',
      enable: true,
    );
    bluetooth.device.failsDiscovery = true;
    await expectLater(ble.discoverServices(address), throwsA(anything));

    final values = ble.onCharacteristicValueChanged
        .map((e) => e.value.toList())
        .take(2)
        .toList();
    await ble.writeCharacteristic(
      address: address,
      serviceUuid: 'ffe0',
      characteristicUuid: 'ffe1',
      value: Uint8List.fromList([1]),
    );
    expect(await values.timeout(const Duration(seconds: 2)), [
      [1],
      [2],
    ]);
  });

  test('reports a link the peripheral drops', () async {
    await pickAndConnect();
    final dropped = ble.onConnectionStateChanged.first;

    bluetooth.device.dropLink();

    expect((await dropped).state, GattConnectionState.disconnected);
  });

  test('refuses to scan, and a device it was never given', () async {
    await expectLater(
      ble.start(),
      throwsA(
        isA<PlatformException>().having((e) => e.code, 'code', 'unsupported'),
      ),
    );
    await expectLater(
      ble.connect(address: 'unknown'),
      throwsA(isA<PlatformException>()),
    );
  });
}

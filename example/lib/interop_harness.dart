// The central half of the interop harness.
//
// It is not a demo. It scans for the peripheral harness, runs every call the
// plugin serves against it, and reports each one on stdout as a `HARNESS|`
// line for `tool/interop_test.dart` to read. Run it with:
//
//     flutter run -d <device> -t lib/interop_harness.dart
//
// After the calls themselves it sends a burst of writes without response and
// one long write, asks for indications, then disconnects and reconnects three
// times and once more with no pause. Through the peripheral's control
// characteristic it opens the run, asks for a report of what the peripheral
// saw, asks it for a notification larger than the MTU and asks it to call
// `start` again while connected. Last, it checks that a second listener on the
// state stream and on the scan results is served too.
//
// With `--dart-define=HARNESS_MANUAL=true`, which the driver's `--manual`
// passes, it then keeps a link to the peripheral up for good, reporting each
// time it comes up or goes down, while the operator turns Bluetooth off and
// on again on either device.
//
// The other half is `example/lib/interop_harness.dart` in
// flutter_ble_peripheral, which has to be advertising before this starts.

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_ble_central/flutter_ble_central.dart';

/// The service the peripheral harness serves, and the only thing this connects
/// to. Kept in step with `harnessServiceUuid` on the peripheral side.
const harnessServiceUuid = 'bf27730d-860a-4e09-889c-2d8b6a9e0fe7';

/// What the two halves speak, reported in `READY` by both.
///
/// Kept in step with `harnessProtocolVersion` on the peripheral side and in
/// `tool/interop_test.dart`, which refuses to pair halves that disagree; bump
/// all three on any change to the layout, the commands or the echo.
const harnessProtocolVersion = 2;

/// Whether to run the pairing calls that a platform actually serves.
///
/// Off by default: pairing puts a system dialog in front of the person running
/// the harness and leaves a bond behind afterwards, neither of which belongs in
/// a run meant to be unattended. The calls a platform is expected to refuse are
/// still checked, since refusing costs nothing.
const runBondingCalls = bool.fromEnvironment('HARNESS_BONDING');

/// Whether to keep a link up after the run, for the driver's `--manual` steps.
const runManualSteps = bool.fromEnvironment('HARNESS_MANUAL');

/// The third characteristic the peripheral harness serves, addressed here in
/// the 16 bit form on purpose: the peripheral declares it short, reports it
/// long, and this proves a short form reaches the same characteristic.
const harnessComboUuidShort = 'ff01';

/// [harnessComboUuidShort] as the peripheral reports it.
const harnessComboUuid = '0000ff01-0000-1000-8000-00805f9b34fb';

/// The characteristic the peripheral serves as readable and nothing else.
const harnessReadOnlyUuidShort = 'ff02';

/// [harnessReadOnlyUuidShort] as the peripheral reports it.
const harnessReadOnlyUuid = '0000ff02-0000-1000-8000-00805f9b34fb';

/// The peripheral's control characteristic, written with response.
///
/// Each write is one command: the first byte names it and the rest are its
/// arguments, with numbers big endian. Kept in step with the peripheral side,
/// which documents what each one does there.
const harnessControlUuid = '0000ff03-0000-1000-8000-00805f9b34fb';

/// `[0x01, version]`: opens a run on the peripheral.
const commandHello = 0x01;

/// `[0x02, writes (2 bytes)]`: has the peripheral report what it saw.
const commandReport = 0x02;

/// `[0x03, mtu (2 bytes)]`: has the peripheral notify more than the MTU allows.
const commandOversizedNotify = 0x03;

/// `[0x04]`: has the peripheral call `start` again with the same service.
const commandRestart = 0x04;

/// The longest write the peripheral echoes as it is. A longer one comes back
/// as `[summaryMarker, length (2 bytes), sum (2 bytes)]`, where sum is the
/// bytes added up, modulo 65536.
const echoLimit = 20;

/// The first byte of that summary.
const summaryMarker = 0xfe;

/// The descriptor a central writes to subscribe: `01 00` asks for
/// notifications and `02 00` for indications.
const clientConfigUuid = '00002902-0000-1000-8000-00805f9b34fb';

/// How many writes without response the burst sends.
const burstSize = 50;

/// A service uuid nothing serves, for checking that a filtered scan leaves out
/// what it was not asked for.
const absentServiceUuid = '0000fffe-0000-1000-8000-00805f9b34fb';

/// How long to wait for the peripheral to turn up in a scan.
const scanTimeout = Duration(seconds: 30);

/// How long a scan that should report nothing is watched before it counts as
/// having reported nothing.
const negativeScanWindow = Duration(seconds: 6);

/// How long any single call is given before it counts as hung.
const callTimeout = Duration(seconds: 20);

/// How long a check made of several calls, such as a whole reconnect, is given.
const linkTimeout = Duration(seconds: 90);

/// How long Windows keeps the radio link up after `disconnect` has let go of
/// it. WinRT has no call that drops a link; the system does so once nothing
/// has used it for a few seconds, and a connect before then reuses it.
final Duration linkReleaseDelay = Platform.isWindows
    ? const Duration(seconds: 5)
    : Duration.zero;

void main() => runApp(const InteropHarnessApp());

/// Names this platform the way the report does.
String get platformName {
  if (Platform.isAndroid) return 'android';
  if (Platform.isIOS) return 'ios';
  if (Platform.isMacOS) return 'macos';
  if (Platform.isWindows) return 'windows';
  if (Platform.isLinux) return 'linux';
  return 'unknown';
}

/// The calls this platform is documented not to serve, which are expected to
/// throw a `PlatformException` with code `unsupported`.
///
/// This is the README's support matrix written down, so a run that disagrees
/// with it is either a bug in the plugin or a stale README.
Set<String> get unsupportedHere {
  if (Platform.isAndroid) return const {};
  if (Platform.isIOS || Platform.isMacOS) {
    return const {
      'createBond',
      'removeBond',
      'getBondState',
      'requestConnectionPriority',
      'readPhy',
      'setPreferredPhy',
      'beginReliableWrite',
      'executeReliableWrite',
      'abortReliableWrite',
    };
  }
  if (Platform.isWindows) {
    return {
      'readRssi',
      'readPhy',
      'setPreferredPhy',
      if (!_isWindows11) 'requestConnectionPriority',
      'beginReliableWrite',
      'executeReliableWrite',
      'abortReliableWrite',
    };
  }
  return const {};
}

// Windows 11 still reports itself as 10.0; the build number tells them apart.
bool get _isWindows11 {
  final version = Platform.operatingSystemVersion;
  final build = RegExp(r'Build (\d+)').firstMatch(version);
  return build != null && int.parse(build.group(1)!) >= 22000;
}

/// One line of the protocol the orchestrator reads.
void emit(String kind, List<String> fields) {
  // Stdout is the whole point of the harness: the orchestrator reads it.
  // ignore: avoid_print
  print('HARNESS|$kind|${fields.join('|')}');
}

/// How one check came out.
enum Outcome {
  /// It did what this platform says it does.
  pass,

  /// It did not.
  fail,

  /// Not run, and not a verdict either way.
  skip,

  /// Run for the record, with nothing asserted about the answer.
  info,
}

/// One check and what it came to.
class CheckResult {
  /// Records a finished check.
  CheckResult(this.name, this.outcome, this.detail);

  /// The call, or the step, being checked.
  final String name;

  /// How it came out.
  final Outcome outcome;

  /// What it returned, or why it failed.
  final String detail;
}

/// The central half of the harness.
class InteropHarnessApp extends StatefulWidget {
  /// Creates the harness app.
  const InteropHarnessApp({super.key});

  @override
  State<InteropHarnessApp> createState() => _InteropHarnessAppState();
}

class _InteropHarnessAppState extends State<InteropHarnessApp> {
  final _ble = FlutterBleCentral();
  final _results = <CheckResult>[];

  /// What the peripheral notified, with the characteristic it came in on, so a
  /// round trip can insist on the one it expects rather than any notification.
  final _notified = StreamController<CharacteristicValue>.broadcast();

  StreamSubscription<CharacteristicValue>? _valueSub;

  String? _address;
  // The harness peripheral's own, until discovery says otherwise, so the
  // link can still be watched when the data checks never got that far.
  String _txUuid = '6e400003-b5a3-f393-e0a9-e50e24dcca9e';
  String _rxUuid = '6e400002-b5a3-f393-e0a9-e50e24dcca9e';

  /// The combined read, write and notify characteristic, once discovery has
  /// found it. Null on a peripheral that predates it.
  String? _comboUuid;

  /// The MTU the link settled on, for the checks that have to exceed it.
  var _mtu = 23;

  /// Writes the peripheral should have seen by the time it reports, counting
  /// only those that were accepted.
  var _writesSent = 0;

  /// Whether the peripheral took the hello, which every command relies on.
  var _controlReady = false;

  StreamSubscription<CentralState>? _stateSub;
  CentralState? _centralState;

  @override
  void initState() {
    super.initState();
    unawaited(_run());
  }

  @override
  void dispose() {
    unawaited(_valueSub?.cancel());
    unawaited(_stateSub?.cancel());
    unawaited(_notified.close());
    super.dispose();
  }

  void _report(String name, Outcome outcome, String detail) {
    emit('CHECK', [name, outcome.name.toUpperCase(), detail]);
    if (mounted) {
      setState(() => _results.add(CheckResult(name, outcome, detail)));
    }
  }

  /// Runs [body] as one check, deciding pass or fail from whether this platform
  /// is supposed to serve [name] at all.
  ///
  /// A call the platform refuses by name passes when the refusal is exactly the
  /// documented one, and a call it serves passes when it answers.
  Future<void> _check(
    String name,
    Future<String> Function() body, {
    Duration timeout = callTimeout,
  }) async {
    final expectedUnsupported = unsupportedHere.contains(name);
    try {
      final detail = await body().timeout(timeout);
      _report(
        name,
        expectedUnsupported ? Outcome.fail : Outcome.pass,
        expectedUnsupported
            ? 'expected unsupported, but it answered: $detail'
            : detail,
      );
    } on TimeoutException {
      _report(name, Outcome.fail, 'timed out after ${timeout.inSeconds}s');
    } on PlatformException catch (error) {
      if (expectedUnsupported && error.code == 'unsupported') {
        _report(name, Outcome.pass, 'unsupported, as documented');
      } else if (expectedUnsupported) {
        _report(
          name,
          Outcome.fail,
          'expected code unsupported, got ${error.code}: ${error.message}',
        );
      } else {
        _report(name, Outcome.fail, '${error.code}: ${error.message}');
      }
    } on Object catch (error) {
      _report(name, Outcome.fail, '$error');
    }
  }

  /// Runs [body] for the record. Whatever it answers is reported, and a failure
  /// is not held against the run.
  Future<void> _observe(String name, Future<String> Function() body) async {
    try {
      _report(name, Outcome.info, await body().timeout(callTimeout));
    } on PlatformException catch (error) {
      _report(name, Outcome.info, '${error.code}: ${error.message}');
    } on Object catch (error) {
      _report(name, Outcome.info, '$error');
    }
  }

  Future<void> _run() async {
    emit('READY', [platformName, '$harnessProtocolVersion']);
    // Listening from the start, so the late listener checked at the end really
    // is the second one, and so `--manual` can see the radio go.
    _stateSub = _ble.onCentralStateChanged.listen((state) {
      _centralState = state;
      emit('EVENT', ['centralState', state.name]);
    });
    try {
      if (!await _setUp()) return;
      final address = await _findPeripheral();
      if (address == null) return;
      _address = address;

      if (!await _connect(address)) return;
      if (!await _discover(address)) return;
      await _hello(address);

      await _linkChecks(address);
      await _dataChecks(address);
      await _matrixChecks(address);
      await _burstChecks(address);
      await _longWriteChecks(address);
      await _indicationChecks(address);
      await _oversizedNotifyChecks(address);
      await _tearDown(address);
      await _reconnectChecks(address);
      await _restartChecks();
      await _listenerChecks();
    } on Object catch (error) {
      emit('FATAL', ['$error']);
    } finally {
      final passed = _results.where((r) => r.outcome == Outcome.pass).length;
      final failed = _results.where((r) => r.outcome == Outcome.fail).length;
      final skipped = _results.where((r) => r.outcome == Outcome.skip).length;
      emit('DONE', ['$passed', '$failed', '$skipped']);
      if (runManualSteps) unawaited(_watchLink());
    }
  }

  /// The calls that need no peripheral.
  Future<bool> _setUp() async {
    await _check('isSupported', () async {
      final supported = await _ble.isSupported;
      if (!supported) throw StateError('BLE is not supported here');
      return 'true';
    });

    await _check('requestPermission', () async {
      // The request answers before the system dialog is dismissed, so the first
      // run on a device has to wait for whoever is at it to allow Bluetooth.
      var state = await _ble.requestPermission();
      final deadline = DateTime.now().add(const Duration(seconds: 90));
      while (!_granted(state) && DateTime.now().isBefore(deadline)) {
        emit('WAITING', ['Allow Bluetooth on this device to continue']);
        await Future<void>.delayed(const Duration(seconds: 2));
        state = await _ble.hasPermission();
      }
      if (!_granted(state)) throw StateError('permission is ${state.name}');
      return state.name;
    });

    await _check('isBluetoothOn', () async {
      final on = await _ble.isBluetoothOn;
      if (!on) throw StateError('the adapter is off');
      return 'true';
    });

    final blocked = _results.any((r) => r.outcome == Outcome.fail);
    if (blocked) emit('FATAL', ['The adapter is not usable; nothing else ran']);
    return !blocked;
  }

  static bool _granted(CentralBluetoothState state) =>
      state == CentralBluetoothState.granted ||
      state == CentralBluetoothState.ready;

  /// How long to keep scanning after the first match, to notice a second
  /// peripheral serving the same uuid.
  static const _settleWindow = Duration(seconds: 3);

  /// Scans until the peripheral harness turns up, and answers its address.
  Future<String?> _findPeripheral() async {
    final found = Completer<String>();
    // Every peripheral serving the uuid, not just the first: a second one is
    // usually a copy of the app left running from an earlier session, and it
    // would answer discovery and reads while echoing nothing, which reads as a
    // plugin bug rather than the stale process it is.
    final matched = <String>{};

    final subscription = _ble.onScanResult.listen((result) {
      final address = result.device?.address;
      if (address == null) return;
      final uuids = result.scanRecord?.serviceUuids ?? const <String?>[];
      final matches = uuids.any(
        (uuid) => uuid?.toLowerCase() == harnessServiceUuid,
      );
      if (!matches) return;
      matched.add(address);
      if (!found.isCompleted) found.complete(address);
    });

    try {
      // Filtered, which is the only kind iOS reports in the background, and
      // the filter is the harness service, so a peripheral that turns up here
      // has already passed the filter.
      await _check('startScan.filtered', () async {
        final state = await _ble.start(serviceUuids: [harnessServiceUuid]);
        if (state != CentralBluetoothState.ready &&
            state != CentralBluetoothState.granted) {
          throw StateError('scan did not start: ${state.name}');
        }
        return state.name;
      });

      final address = await found.future.timeout(
        scanTimeout,
        onTimeout: () => '',
      );
      if (address.isEmpty) {
        _report(
          'findPeripheral',
          Outcome.fail,
          'no peripheral advertising $harnessServiceUuid within '
              '${scanTimeout.inSeconds}s',
        );
        emit('FATAL', ['The peripheral harness was never seen']);
        return null;
      }
      _report('findPeripheral', Outcome.pass, address);

      // Kept scanning a moment longer, so a second one has a chance to show up.
      await Future<void>.delayed(_settleWindow);
      await _check('stopScan', () async => (await _ble.stop()).name);

      await _checkFilterExcludes();

      if (matched.length > 1) {
        _report(
          'onePeripheralOnly',
          Outcome.fail,
          '${matched.length} peripherals serve $harnessServiceUuid '
              '(${matched.join(', ')}). Close the extra one: the results below '
              'are whichever answered, not necessarily the harness.',
        );
      } else {
        _report('onePeripheralOnly', Outcome.pass, '1');
      }
      return address;
    } finally {
      await subscription.cancel();
    }
  }

  /// Scans for a service nothing serves, and insists the harness stays out of
  /// the results.
  ///
  /// A filter that is accepted and then ignored looks exactly like a working
  /// one until something depends on it, which on iOS is every background scan,
  /// so the exclusion is worth a check of its own.
  Future<void> _checkFilterExcludes() async {
    var seen = false;
    final subscription = _ble.onScanResult.listen((result) {
      final uuids = result.scanRecord?.serviceUuids ?? const <String?>[];
      if (uuids.any((uuid) => uuid?.toLowerCase() == harnessServiceUuid)) {
        seen = true;
      }
    });

    try {
      await _check('startScan.filterExcludes', () async {
        final state = await _ble.start(serviceUuids: [absentServiceUuid]);
        if (state != CentralBluetoothState.ready &&
            state != CentralBluetoothState.granted) {
          throw StateError('scan did not start: ${state.name}');
        }
        await Future<void>.delayed(negativeScanWindow);
        if (seen) {
          throw StateError(
            'the harness was reported by a scan filtered on '
            '$absentServiceUuid',
          );
        }
        return 'nothing reported in ${negativeScanWindow.inSeconds}s';
      });
    } finally {
      await subscription.cancel();
      await _ble.stop();
    }
  }

  Future<bool> _connect(String address) async {
    final connected = _ble.onConnectionStateChanged
        .where(
          (event) =>
              event.address == address &&
              event.state == GattConnectionState.connected,
        )
        .first;

    await _check('connect', () async {
      await _ble.connect(address: address);
      // connect answers as soon as the request is in on every platform, so the
      // link is up only when the stream says so.
      await connected.timeout(callTimeout);
      return 'connected';
    });

    if (_results.last.outcome == Outcome.fail) {
      emit('FATAL', ['Could not connect; nothing else ran']);
      return false;
    }

    await _check('getConnectionState', () async {
      final state = await _ble.getConnectionState(address);
      if (state != GattConnectionState.connected) {
        throw StateError('reported ${state.name} while connected');
      }
      return state.name;
    });
    return true;
  }

  Future<bool> _discover(String address) async {
    var services = const <GattService>[];

    await _check('discoverServices', () async {
      services = await _ble.discoverServices(address);
      if (services.isEmpty) throw StateError('no services');
      return '${services.length} services';
    });

    final service = services.firstWhereOrNull(
      (s) => s.uuid.toLowerCase() == harnessServiceUuid,
    );

    await _check('harnessService', () async {
      if (service == null) {
        throw StateError('$harnessServiceUuid is not among what it serves');
      }
      return '${(service.characteristics ?? []).length} characteristics';
    });
    if (service == null) {
      emit('FATAL', ['The harness service is missing; nothing else ran']);
      return false;
    }

    final characteristics = service.characteristics ?? const [];
    final tx = characteristics.firstWhereOrNull(
      (c) => c.properties.notify || c.properties.indicate,
    );
    final rx = characteristics.firstWhereOrNull(
      (c) => c.properties.write || c.properties.writeWithoutResponse,
    );

    await _check('txCharacteristic', () async {
      if (tx == null) throw StateError('nothing on the service notifies');
      return tx.uuid;
    });
    await _check('rxCharacteristic', () async {
      if (rx == null) throw StateError('nothing on the service accepts writes');
      return rx.uuid;
    });
    if (tx == null || rx == null) {
      emit('FATAL', ['No TX/RX pair; the data checks did not run']);
      return false;
    }

    _txUuid = tx.uuid;
    _rxUuid = rx.uuid;

    // The third characteristic, which the peripheral declares with a 16 bit
    // uuid and serves as readable, writable and notifying at once.
    final combo = characteristics.firstWhereOrNull(
      (c) => c.uuid.toLowerCase() == harnessComboUuid,
    );
    await _check('comboCharacteristic', () async {
      if (combo == null) {
        throw StateError('$harnessComboUuid is not among what it serves');
      }
      final writes =
          combo.properties.write || combo.properties.writeWithoutResponse;
      final notifies = combo.properties.notify || combo.properties.indicate;
      if (!writes || !notifies) {
        throw StateError(
          'serves $harnessComboUuid but it '
          '${writes ? 'does not notify' : 'does not take writes'}',
        );
      }
      return '${combo.uuid} writes and notifies';
    });
    _comboUuid = combo?.uuid;

    await _check('characteristicCount', () async {
      if (characteristics.length < 3) {
        throw StateError(
          'expected the three characteristics the harness serves, found '
          '${characteristics.length}',
        );
      }
      return '${characteristics.length}';
    });

    // Reported rather than asserted: which descriptors a peripheral exposes is
    // its own business, and the platforms differ on what they hand back.
    final descriptors = characteristics
        .expand((c) => c.descriptors ?? const <GattDescriptor>[])
        .map((d) => d.uuid)
        .toList();
    _report('descriptors', Outcome.info, descriptors.join(', '));
    return true;
  }

  /// What the link itself reports.
  Future<void> _linkChecks(String address) async {
    await _check('requestMtu', () async {
      final mtu = await _ble.requestMtu(address: address, mtu: 185);
      if (mtu < 23) throw StateError('$mtu is below the 23 byte minimum');
      _mtu = mtu;
      return '$mtu';
    });

    await _check('readRssi', () async {
      final rssi = await _ble.readRssi(address);
      if (rssi >= 0 || rssi < -127) throw StateError('$rssi is not plausible');
      return '$rssi dBm';
    });
  }

  /// Subscribing, writing, and the round trip the peripheral echoes back.
  Future<void> _dataChecks(String address) async {
    final txUuid = _txUuid;
    final rxUuid = _rxUuid;

    // Everything, not only TX: which characteristic a notification arrives on
    // is half of what the routing checks are asserting.
    _valueSub = _ble.onCharacteristicValueChanged.listen((event) {
      if (!_notified.isClosed) _notified.add(event);
    });

    await _check('setCharacteristicNotification.enable', () async {
      await _ble.setCharacteristicNotification(
        address: address,
        serviceUuid: harnessServiceUuid,
        characteristicUuid: txUuid,
        enable: true,
      );
      return 'subscribed to $txUuid';
    });

    await _check(
      'writeCharacteristic.withResponse',
      () => _roundTrip(
        address,
        rxUuid,
        Uint8List.fromList([0x01, 0x02, 0x03]),
        withoutResponse: false,
      ),
    );

    await _check(
      'writeCharacteristic.withoutResponse',
      () => _roundTrip(
        address,
        rxUuid,
        Uint8List.fromList([0x0a, 0x0b]),
        withoutResponse: true,
      ),
    );

    // The combined characteristic, addressed by its 16 bit uuid: subscribing,
    // writing and having the echo come back on that same characteristic is the
    // whole of what a multi-characteristic layout adds, and the short form
    // proves the uuid parsing agrees across the two plugins.
    final comboUuid = _comboUuid;
    if (comboUuid == null) {
      _report(
        'combo.roundTrip',
        Outcome.skip,
        'the peripheral does not serve $harnessComboUuid',
      );
    } else {
      await _check('combo.subscribeByShortUuid', () async {
        await _ble.setCharacteristicNotification(
          address: address,
          serviceUuid: harnessServiceUuid,
          characteristicUuid: harnessComboUuidShort,
          enable: true,
        );
        return 'subscribed to $harnessComboUuidShort';
      });

      await _check(
        'combo.roundTrip',
        () => _roundTrip(
          address,
          harnessComboUuidShort,
          Uint8List.fromList([0x11, 0x22]),
          withoutResponse: false,
          expectOn: comboUuid,
        ),
      );

      // Written to RX, which cannot notify, so this one has to come back on TX
      // even though the central is now subscribed to both.
      await _check(
        'multiCharacteristic.routing',
        () => _roundTrip(
          address,
          rxUuid,
          Uint8List.fromList([0x33]),
          withoutResponse: false,
        ),
      );

      // Asserted rather than reported: a read named by the short uuid has to
      // reach the same characteristic as its long form, and the way that broke
      // was the read never coming back at all.
      await _check('combo.read', () async {
        final value = await _ble.readCharacteristic(
          address: address,
          serviceUuid: harnessServiceUuid,
          characteristicUuid: harnessComboUuidShort,
        );
        return '${value.length} bytes';
      });
    }

    await _observe('readCharacteristic', () async {
      final value = await _ble.readCharacteristic(
        address: address,
        serviceUuid: harnessServiceUuid,
        characteristicUuid: txUuid,
      );
      return '${value.length} bytes';
    });

    // The one characteristic that only reads. Nothing seeds it, so the length
    // is the platform's own business; what is worth knowing is whether a
    // peripheral answers a read on a characteristic that never notifies.
    await _observe('readOnly.read', () async {
      final value = await _ble.readCharacteristic(
        address: address,
        serviceUuid: harnessServiceUuid,
        characteristicUuid: harnessReadOnlyUuidShort,
      );
      return '${value.length} bytes';
    });

    // The only descriptor a notifying characteristic is sure to have is the
    // client configuration one, and the platforms disagree about reading and
    // writing it by hand, so both are recorded rather than asserted.
    await _observe('readDescriptor', () async {
      final value = await _ble.readDescriptor(
        address: address,
        serviceUuid: harnessServiceUuid,
        characteristicUuid: txUuid,
        descriptorUuid: clientConfigUuid,
      );
      return '${value.length} bytes';
    });
    await _observe('writeDescriptor', () async {
      await _ble.writeDescriptor(
        address: address,
        serviceUuid: harnessServiceUuid,
        characteristicUuid: txUuid,
        descriptorUuid: clientConfigUuid,
        value: Uint8List.fromList([0x01, 0x00]),
      );
      return 'written';
    });
  }

  /// Writes [value] to [rxUuid] and waits for the peripheral to echo it back on
  /// [expectOn], which defaults to TX.
  ///
  /// One round trip proves the write arrived, the subscription is live, the
  /// bytes survived both directions, and the echo came back on the
  /// characteristic it was supposed to rather than on whichever one the
  /// peripheral notifies most easily.
  Future<String> _roundTrip(
    String address,
    String rxUuid,
    Uint8List value, {
    required bool withoutResponse,
    String? expectOn,
  }) async {
    final wanted = (expectOn ?? _txUuid).toLowerCase();
    final echo = _notified.stream
        .firstWhere((e) => e.characteristicUuid.toLowerCase() == wanted)
        .then((e) => e.value);
    await _ble.writeCharacteristic(
      address: address,
      serviceUuid: harnessServiceUuid,
      characteristicUuid: rxUuid,
      value: value,
      withoutResponse: withoutResponse,
    );
    _writesSent++;
    final received = await echo.timeout(callTimeout);
    if (!_sameBytes(received, value)) {
      throw StateError('echoed ${_hex(received)} for ${_hex(value)}');
    }
    return 'round trip of ${value.length} bytes';
  }

  /// The calls whose availability is what is being checked, rather than their
  /// answer.
  Future<void> _matrixChecks(String address) async {
    await _check('readPhy', () async {
      final phy = await _ble.readPhy(address);
      return 'tx ${phy.tx.name}, rx ${phy.rx.name}';
    });

    await _check('setPreferredPhy', () async {
      await _ble.setPreferredPhy(
        address: address,
        txPhy: GattPhy.le2M,
        rxPhy: GattPhy.le2M,
      );
      return 'asked for 2M';
    });

    await _check('requestConnectionPriority', () async {
      await _ble.requestConnectionPriority(
        address: address,
        priority: ConnectionPriority.balanced,
      );
      return 'balanced';
    });

    await _check('beginReliableWrite', () async {
      await _ble.beginReliableWrite(address);
      return 'begun';
    });
    await _check('abortReliableWrite', () async {
      await _ble.abortReliableWrite(address);
      return 'aborted';
    });
    // Only meaningful after a begin that took, so it is checked last and its
    // failure on a platform that never began is expected.
    await _check('executeReliableWrite', () async {
      await _ble.beginReliableWrite(address);
      await _ble.executeReliableWrite(address);
      return 'committed';
    });

    await _check('getBondState', () async {
      return (await _ble.getBondState(address)).name;
    });

    // Pairing is left alone unless it is asked for: it puts a dialog in front
    // of whoever runs this and leaves a bond behind. The platforms that are
    // supposed to refuse it are still checked, since refusing is free.
    final bondingRefused = unsupportedHere.contains('createBond');
    if (bondingRefused || runBondingCalls) {
      await _check('createBond', () async {
        await _ble.createBond(address);
        return 'requested';
      });
      await _check('removeBond', () async {
        await _ble.removeBond(address);
        return 'removed';
      });
    } else {
      const how = 'pass --dart-define=HARNESS_BONDING=true';
      _report('createBond', Outcome.skip, how);
      _report('removeBond', Outcome.skip, how);
    }
  }

  Future<void> _tearDown(String address) async {
    await _check('setCharacteristicNotification.disable', () async {
      await _ble.setCharacteristicNotification(
        address: address,
        serviceUuid: harnessServiceUuid,
        characteristicUuid: _txUuid,
        enable: false,
      );
      return 'unsubscribed';
    });

    // Asked for while still connected, once the unsubscribe it reports on has
    // had a moment to reach the peripheral.
    if (_controlReady) {
      await Future<void>.delayed(const Duration(seconds: 1));
      await _check('control.report', () async {
        await _control(address, [
          commandReport,
          _writesSent >> 8,
          _writesSent & 0xff,
        ]);
        return '$_writesSent writes made';
      });
    }

    final disconnected = _ble.onConnectionStateChanged
        .where(
          (event) =>
              event.address == address &&
              event.state == GattConnectionState.disconnected,
        )
        .first;

    await _check('disconnect', () async {
      await _ble.disconnect(address);
      await disconnected.timeout(callTimeout);
      return 'disconnected';
    });
    // So the peripheral sees the link go before the reconnects bring it back.
    await Future<void>.delayed(linkReleaseDelay);

    await _check('getConnectionState.afterDisconnect', () async {
      final state = await _ble.getConnectionState(address);
      if (state != GattConnectionState.disconnected) {
        throw StateError('reported ${state.name} after disconnecting');
      }
      return state.name;
    });
  }

  /// Opens the run on the peripheral through its control characteristic,
  /// which every command after this relies on.
  Future<void> _hello(String address) async {
    await _check('control.hello', () async {
      await _control(address, [commandHello, harnessProtocolVersion]);
      return 'protocol $harnessProtocolVersion';
    });
    _controlReady = _results.last.outcome == Outcome.pass;
  }

  Future<void> _control(String address, List<int> command) =>
      _ble.writeCharacteristic(
        address: address,
        serviceUuid: harnessServiceUuid,
        characteristicUuid: harnessControlUuid,
        value: Uint8List.fromList(command),
      );

  /// Writes without response sent back to back, the way a stream of sensor
  /// or MIDI data goes out, have to arrive whole and in the order they left.
  Future<void> _burstChecks(String address) async {
    const marker = 0xb5;
    final tx = _txUuid.toLowerCase();

    await _check('burst.withoutResponse', () async {
      final echoes = <int>[];
      final all = Completer<void>();
      final subscription = _notified.stream
          .where(
            (e) =>
                e.characteristicUuid.toLowerCase() == tx &&
                e.value.length == 2 &&
                e.value.first == marker,
          )
          .listen((e) {
            echoes.add(e.value[1]);
            if (echoes.length == burstSize && !all.isCompleted) all.complete();
          });

      try {
        // Not awaited one by one: queueing them is the platform's job.
        final writes = [
          for (var i = 0; i < burstSize; i++)
            _ble
                .writeCharacteristic(
                  address: address,
                  serviceUuid: harnessServiceUuid,
                  characteristicUuid: _rxUuid,
                  value: Uint8List.fromList([marker, i]),
                  withoutResponse: true,
                )
                .then((_) => true, onError: (Object _) => false),
        ];
        final accepted = (await Future.wait(writes)).where((ok) => ok).length;
        _writesSent += accepted;
        if (accepted < burstSize) {
          throw StateError(
            '${burstSize - accepted} of $burstSize writes threw',
          );
        }
        await all.future.timeout(const Duration(seconds: 12), onTimeout: () {});
      } finally {
        await subscription.cancel();
      }

      if (echoes.length < burstSize) {
        final missing = [
          for (var i = 0; i < burstSize; i++)
            if (!echoes.contains(i)) i + 1,
        ];
        throw StateError(
          '${echoes.length} of $burstSize echoes arrived, missing '
          '${missing.take(8).join(', ')}${missing.length > 8 ? '...' : ''}',
        );
      }
      for (var i = 0; i < burstSize; i++) {
        if (echoes[i] != i) {
          throw StateError(
            'out of order: echo ${i + 1} was write ${echoes[i] + 1}',
          );
        }
      }
      return '$burstSize of $burstSize echoes, in order';
    }, timeout: linkTimeout);
  }

  /// A write with response longer than one packet carries, which the platform
  /// splits into prepared writes, has to reach the peripheral as one value.
  ///
  /// Too long to echo, so the peripheral answers with its length and sum.
  Future<void> _longWriteChecks(String address) async {
    const length = 512;
    if (_mtu - 3 >= length) {
      _report(
        'longWrite',
        Outcome.skip,
        'an MTU of $_mtu carries $length bytes in one packet',
      );
      return;
    }

    final tx = _txUuid.toLowerCase();
    await _check('longWrite', () async {
      final value = Uint8List.fromList([
        for (var i = 0; i < length; i++) i & 0xff,
      ]);
      final sum = value.fold<int>(0, (total, byte) => total + byte) & 0xffff;
      final summary = _notified.stream
          .firstWhere(
            (e) =>
                e.characteristicUuid.toLowerCase() == tx &&
                e.value.isNotEmpty &&
                e.value.first == summaryMarker,
          )
          .then((e) => e.value);

      await _ble.writeCharacteristic(
        address: address,
        serviceUuid: harnessServiceUuid,
        characteristicUuid: _rxUuid,
        value: value,
      );
      _writesSent++;

      final got = await summary.timeout(const Duration(seconds: 12));
      if (got.length != 5) {
        throw StateError('expected a 5 byte summary, got ${_hex(got)}');
      }
      final gotLength = got[1] << 8 | got[2];
      final gotSum = got[3] << 8 | got[4];
      if (gotLength != length) {
        throw StateError(
          'the peripheral received $gotLength of $length bytes in one write',
        );
      }
      if (gotSum != sum) {
        throw StateError(
          'all $length bytes arrived but sum to $gotSum, not '
          '$sum',
        );
      }
      return '$length bytes over an MTU of $_mtu';
    }, timeout: linkTimeout);

    // A peripheral that got the value in pieces answers each one, and those
    // answers belong here rather than in the next check.
    await Future<void>.delayed(const Duration(seconds: 2));
  }

  /// Indications on the combined characteristic, which offers both kinds.
  ///
  /// Subscribing picks notifications whenever a characteristic offers both, so
  /// indications are asked for by writing the client configuration descriptor
  /// by hand. Core Bluetooth refuses that write, which is only recorded.
  Future<void> _indicationChecks(String address) async {
    final comboUuid = _comboUuid;
    if (comboUuid == null) {
      _report(
        'indicate.roundTrip',
        Outcome.skip,
        'the peripheral does not serve $harnessComboUuid',
      );
      return;
    }

    var asked = false;
    await _observe('indicate.subscribe', () async {
      await _ble.writeDescriptor(
        address: address,
        serviceUuid: harnessServiceUuid,
        characteristicUuid: harnessComboUuidShort,
        descriptorUuid: clientConfigUuid,
        value: Uint8List.fromList([0x02, 0x00]),
      );
      asked = true;
      return 'asked for indications';
    });

    await _check('indicate.roundTrip', () async {
      final detail = await _roundTrip(
        address,
        harnessComboUuidShort,
        Uint8List.fromList([0x44, 0x55]),
        withoutResponse: false,
        expectOn: comboUuid,
      );
      return asked
          ? '$detail, after asking for indications'
          : '$detail, by whichever kind this central subscribed with';
    });
  }

  /// Asks the peripheral to notify more than the MTU carries.
  ///
  /// The peripheral's `sendData` is expected to refuse, which it reports as a
  /// check of its own; what reaches this side, if anything, is only recorded.
  Future<void> _oversizedNotifyChecks(String address) async {
    if (!_controlReady) {
      _report('control.oversizedNotify', Outcome.skip, 'no control channel');
      return;
    }

    final tx = _txUuid.toLowerCase();
    final arrived = <int>[];
    final subscription = _notified.stream
        .where((e) => e.characteristicUuid.toLowerCase() == tx)
        .listen((e) => arrived.add(e.value.length));
    try {
      await _check('control.oversizedNotify', () async {
        await _control(address, [
          commandOversizedNotify,
          _mtu >> 8,
          _mtu & 0xff,
        ]);
        return 'asked for more than an MTU of $_mtu carries';
      });
      await Future<void>.delayed(const Duration(seconds: 3));
    } finally {
      await subscription.cancel();
    }
    _report(
      'oversizedNotify.received',
      Outcome.info,
      arrived.isEmpty
          ? 'nothing arrived'
          : 'notifications of ${arrived.join(', ')} bytes arrived',
    );
  }

  /// Connecting again after a disconnect, three times over, then once more
  /// with no pause between the two, which is where a handle left over from
  /// the last link gets in the way. Leaves the link up.
  Future<void> _reconnectChecks(String address) async {
    for (var cycle = 1; cycle <= 3; cycle++) {
      await _check('reconnect.$cycle', () async {
        final detail = await _openLink(address);
        await _closeLink(address);
        await Future<void>.delayed(linkReleaseDelay);
        return detail;
      }, timeout: linkTimeout);
    }

    await _check('reconnect.immediate', () async {
      await _openLink(address);
      await _step('disconnect', () => _ble.disconnect(address));
      return await _openLink(address);
    }, timeout: linkTimeout);
  }

  /// The peripheral calling `start` again with the same service while this
  /// central is connected.
  ///
  /// Whether the link survives that is the platform's business, so it is only
  /// recorded. What is asserted is that the service can be used again
  /// afterwards: on the same link when it survived, and on a new one either
  /// way, found by scanning since a new advertisement may bring a new address.
  Future<void> _restartChecks() async {
    final address = _address;
    if (address == null || !_controlReady) {
      _report('control.restart', Outcome.skip, 'no control channel');
      return;
    }

    final dropped = _ble.onConnectionStateChanged
        .where(
          (event) =>
              event.address == address &&
              event.state == GattConnectionState.disconnected,
        )
        .first
        .then((_) => true);

    await _check('control.restart', () async {
      await _control(address, [commandRestart]);
      return 'asked the peripheral to start again';
    });

    final wentDown = await dropped.timeout(
      const Duration(seconds: 10),
      onTimeout: () => false,
    );
    _report(
      'restart.link',
      Outcome.info,
      wentDown ? 'the link dropped' : 'the link survived',
    );

    if (!wentDown) {
      await _check(
        'restart.sameLink',
        () => _relink(address),
        timeout: linkTimeout,
      );
      await _closeLinkQuietly(address);
    }
    // The old link has to be gone before a new address can be connected to.
    await Future<void>.delayed(linkReleaseDelay);

    var current = address;
    await _check('restart.reconnect', () async {
      current = await _step('scan', _scanFor);
      _address = current;
      final detail = await _openLink(current);
      return current == address ? detail : '$detail, at $current';
    }, timeout: linkTimeout);
    await _closeLinkQuietly(current);
  }

  /// A second listener on a stream another is already following, which an
  /// app ends up with as soon as two screens care about Bluetooth.
  Future<void> _listenerChecks() async {
    await _check('listeners.lateState', () async {
      try {
        final state = await _ble.onCentralStateChanged.first.timeout(
          const Duration(seconds: 3),
        );
        return state.name;
      } on TimeoutException {
        throw StateError(
          'got nothing in 3s, while the first listener last saw '
          '${_centralState?.name ?? 'nothing'}',
        );
      }
    });

    await _check('listeners.scanResults', () async {
      var typed = 0;
      var raw = 0;
      final both = Completer<void>();
      void settle() {
        if (typed > 0 && raw > 0 && !both.isCompleted) both.complete();
      }

      final typedSub = _ble.onScanResult.listen((result) {
        if (_servesHarness(result)) typed++;
        settle();
      });
      final rawSub = _ble.onRawScanResult.listen((_) {
        raw++;
        settle();
      });
      try {
        await _ble.start(serviceUuids: [harnessServiceUuid]);
        await both.future.timeout(
          const Duration(seconds: 10),
          onTimeout: () {},
        );
      } finally {
        await typedSub.cancel();
        await rawSub.cancel();
        await _stopQuietly();
      }
      final counts = 'onScanResult got $typed, onRawScanResult got $raw';
      if (typed == 0 || raw == 0) throw StateError(counts);
      return counts;
    });
  }

  /// Keeps a link to the peripheral up for the driver's `--manual` steps, and
  /// reports each time it comes up or goes down. The driver decides what those
  /// reports mean; this only brings the link back whenever it can.
  Future<void> _watchLink() async {
    while (mounted) {
      try {
        // Scanning with the radio off would ask the user to turn it on, which
        // is the step the operator is about to take, so wait for it instead.
        // Asked rather than taken from the state stream, since the link can
        // drop before the radio going off is reported there.
        if (!await _ble.isBluetoothOn) {
          throw StateError('Bluetooth is not on');
        }
        final address = await _scanFor();
        _address = address;
        await _openLink(address);
        emit('EVENT', ['link', 'up', address]);

        final disconnected = _ble.onConnectionStateChanged
            .where(
              (event) =>
                  event.address == address &&
                  event.state == GattConnectionState.disconnected,
            )
            .first
            .then((_) => true);
        final poweredOff = _ble.onCentralStateChanged
            .where((state) => state == CentralState.poweredOff)
            .first
            .then((_) => false);

        // The radio going is not a disconnect, so one reported a moment
        // after it still counts as the plugin noticing.
        var noticed = await Future.any([disconnected, poweredOff]);
        if (!noticed) {
          noticed = await disconnected.timeout(
            const Duration(seconds: 5),
            onTimeout: () => false,
          );
        }
        emit('EVENT', [
          'link',
          'down',
          if (noticed) 'disconnected' else 'poweredOff',
        ]);
      } on Object catch (error) {
        emit('EVENT', ['link', 'retrying', _describe(error)]);
        // A link that came up but failed later is still connected, and
        // connecting again would only be refused, so it is closed first.
        final stale = _address;
        if (stale != null) await _closeLinkQuietly(stale);
        await Future<void>.delayed(const Duration(seconds: 3));
      }
    }
  }

  /// Connects, finds the harness service, subscribes to TX and makes one round
  /// trip: everything a link has to do again after it was dropped.
  Future<String> _openLink(String address) async {
    final connected = _ble.onConnectionStateChanged
        .where(
          (event) =>
              event.address == address &&
              event.state == GattConnectionState.connected,
        )
        .first;
    await _step('connect', () async {
      await _ble.connect(address: address);
      await connected.timeout(callTimeout);
    });
    return await _relink(address);
  }

  /// Everything after the connect: discovery, subscribing and a round trip.
  Future<String> _relink(String address) async {
    final services = await _step(
      'discover',
      () => _ble.discoverServices(address),
    );
    if (!services.any((s) => s.uuid.toLowerCase() == harnessServiceUuid)) {
      throw StateError('discover: the harness service is missing');
    }
    await _step(
      'subscribe',
      () => _ble.setCharacteristicNotification(
        address: address,
        serviceUuid: harnessServiceUuid,
        characteristicUuid: _txUuid,
        enable: true,
      ),
    );
    await _step(
      'echo',
      () => _roundTrip(
        address,
        _rxUuid,
        Uint8List.fromList([0x5a]),
        withoutResponse: false,
      ),
    );
    return 'connected, discovered, subscribed and echoed';
  }

  Future<void> _closeLink(String address) async {
    final disconnected = _ble.onConnectionStateChanged
        .where(
          (event) =>
              event.address == address &&
              event.state == GattConnectionState.disconnected,
        )
        .first;
    await _step('disconnect', () async {
      await _ble.disconnect(address);
      await disconnected.timeout(callTimeout);
    });
  }

  /// Closes a link between checks, where a failure to has nothing to add to
  /// the check that comes next.
  Future<void> _closeLinkQuietly(String address) async {
    try {
      await _closeLink(address);
    } on Object {
      // Already gone, or going.
    }
  }

  Future<void> _stopQuietly() async {
    try {
      await _ble.stop();
    } on Object {
      // Not scanning, or the radio is off.
    }
  }

  /// Scans until a peripheral serving the harness service turns up, and
  /// answers its address.
  Future<String> _scanFor() async {
    final found = Completer<String>();
    final subscription = _ble.onScanResult.listen((result) {
      final address = result.device?.address;
      if (address != null && _servesHarness(result) && !found.isCompleted) {
        found.complete(address);
      }
    });
    try {
      await _ble.start(serviceUuids: [harnessServiceUuid]);
      return await found.future.timeout(
        scanTimeout,
        onTimeout: () =>
            throw StateError('not seen within ${scanTimeout.inSeconds}s'),
      );
    } finally {
      await subscription.cancel();
      await _stopQuietly();
    }
  }

  static bool _servesHarness(ScanResult result) =>
      (result.scanRecord?.serviceUuids ?? const <String?>[]).any(
        (uuid) => uuid?.toLowerCase() == harnessServiceUuid,
      );

  /// Runs one step of a longer check, so its failure says which step it was.
  static Future<T> _step<T>(String step, Future<T> Function() body) async {
    try {
      return await body();
    } on Object catch (error) {
      throw StateError('$step: ${_describe(error)}');
    }
  }

  static String _describe(Object error) => switch (error) {
    PlatformException(:final code, :final message) => '$code: $message',
    StateError(:final message) => message,
    TimeoutException() => 'timed out',
    _ => '$error',
  };

  static bool _sameBytes(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static String _hex(Uint8List bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorSchemeSeed: Colors.indigo),
      home: Scaffold(
        appBar: AppBar(
          title: Text('Interop harness — $platformName'),
          bottom: _address == null
              ? null
              : PreferredSize(
                  preferredSize: const Size.fromHeight(20),
                  child: Text(_address!),
                ),
        ),
        body: ListView.builder(
          padding: const EdgeInsets.all(16),
          itemCount: _results.length,
          itemBuilder: (context, index) {
            final result = _results[index];
            return ListTile(
              dense: true,
              leading: Icon(
                _iconFor(result.outcome),
                color: _colorFor(result.outcome),
              ),
              title: Text(result.name),
              subtitle: Text(result.detail),
            );
          },
        ),
      ),
    );
  }

  static IconData _iconFor(Outcome outcome) => switch (outcome) {
    Outcome.pass => Icons.check_circle,
    Outcome.fail => Icons.cancel,
    Outcome.skip => Icons.remove_circle_outline,
    Outcome.info => Icons.info_outline,
  };

  static Color _colorFor(Outcome outcome) => switch (outcome) {
    Outcome.pass => Colors.green,
    Outcome.fail => Colors.red,
    Outcome.skip => Colors.grey,
    Outcome.info => Colors.blue,
  };
}

extension _FirstWhereOrNull<T> on Iterable<T> {
  T? firstWhereOrNull(bool Function(T element) test) {
    for (final element in this) {
      if (test(element)) return element;
    }
    return null;
  }
}

// Runs the interop harness across two devices and reports what each call did.
//
// One device plays the peripheral and the other the central, so a run answers
// one cell of the matrix: iPhone to Mac, Android tablet to Mac, iPhone to
// Windows, and so on. Run it from the root of flutter_ble_central:
//
//     dart run tool/interop_test.dart
//
// It lists the attached devices twice — once to pick the peripheral, once to
// pick the central — then launches
// `flutter_ble_peripheral/example/lib/interop_harness.dart` on the first and
// `example/lib/interop_harness.dart` on the second, and reads the `HARNESS|`
// lines both print. Both halves name their protocol version in `READY`, and a
// pair that disagrees with this tool is refused before any check runs, since
// the two are checked out from different repositories.
//
// The peripheral serves five characteristics: the Nordic UART pair, one that
// is readable, writable and notifying at once, declared with a 16 bit uuid,
// one that only reads, and a control characteristic the central writes
// commands to. Between them the run covers a filtered scan and what a filter
// leaves out, discovery of a layout larger than a pair, a short uuid resolving
// to the same characteristic as its long form, and an echo coming back on the
// characteristic it was written to rather than on whichever one notifies.
//
// After those come a burst of writes without response that has to come back
// whole and in order, a write longer than the MTU, indications, a notification
// larger than the MTU that the peripheral is expected to refuse, three
// reconnects and an immediate one, the peripheral calling `start` again while
// connected, and a second listener on the state and scan streams. Checks made
// on the peripheral's side are listed with the central's, labelled by side.
//
// What it cannot cover, since a scripted run cannot background or kill an app
// and go on talking to it: background scanning and advertising, the state
// restoration that hands a relaunched app its connection or advertisement back,
// and running with no activity attached. Those stay manual.
//
// Options:
//   --peripheral <id>   Skip the first prompt and use this device.
//   --central <id>      Skip the second prompt and use this device.
//   --peripheral-path   Where flutter_ble_peripheral is checked out.
//                       Defaults to ../flutter_ble_peripheral.
//   --bonding           Also run the pairing calls on platforms that serve
//                       them. Off by default: pairing needs someone to answer
//                       a system dialog and leaves a bond behind.
//   --repeat <n>        Run the central half n times against the same
//                       peripheral, which is what shakes out a flaky check.
//   --manual            After the last run, ask whoever is at the devices to
//                       turn Bluetooth off and on, first on the peripheral and
//                       then on the central, and check both notice and recover.
//                       Each prompt gives up after three minutes; answer s to
//                       skip it.
//   --keep-running      Leave both apps running when the checks finish.
//   --help              Print this.
//
// The exit code is 0 only when every run finished with nothing failed, and 2
// when the halves were never paired. Everything both apps print is kept under
// .dart_tool/interop_test/, since a failure is usually explained by a native
// log line rather than by the check that failed.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// What the two harness halves speak. Kept in step with
/// `harnessProtocolVersion` in both harness files.
const harnessProtocolVersion = 2;

/// How long a `--manual` prompt waits for Enter before counting as skipped.
const promptTimeout = Duration(minutes: 3);

const _usage = '''
Runs the BLE interop harness on two attached devices.

  dart run tool/interop_test.dart [options]

  --peripheral <id>          Device to run the peripheral half on.
  --central <id>             Device to run the central half on.
  --peripheral-path <path>   flutter_ble_peripheral checkout
                             (default ../flutter_ble_peripheral).
  --bonding                  Also run the pairing calls.
  --repeat <n>               Run the central half n times (default 1).
  --manual                   Finish with prompted Bluetooth off and on steps.
  --keep-running             Leave both apps running afterwards.
  --help                     Print this.''';

Future<void> main(List<String> arguments) async {
  if (arguments.contains('--help') || arguments.contains('-h')) {
    stdout.writeln(_usage);
    return;
  }
  final options = _Options.parse(arguments);

  final centralExample = Directory('example');
  if (!centralExample.existsSync()) {
    _fail('Run this from the root of flutter_ble_central.');
  }
  final peripheralExample = Directory(
    '${options.peripheralPath}/example',
  );
  if (!peripheralExample.existsSync()) {
    _fail(
      'No peripheral example at ${peripheralExample.path}. '
      'Pass --peripheral-path.',
    );
  }

  final devices = await _listDevices();
  if (devices.length < 2) {
    _fail(
      'Two devices are needed and ${devices.length} were found. '
      'BLE does not work in a simulator.',
    );
  }

  final peripheralDevice = options.peripheralId != null
      ? _byId(devices, options.peripheralId!)
      : _prompt(devices, 'Which device should be the PERIPHERAL?');
  final centralDevice = options.centralId != null
      ? _byId(devices, options.centralId!)
      : _prompt(
          devices.where((d) => d.id != peripheralDevice.id).toList(),
          'Which device should be the CENTRAL?',
        );

  if (peripheralDevice.id == centralDevice.id) {
    _fail('The peripheral and the central have to be different devices.');
  }

  stdout
    ..writeln()
    ..writeln('Peripheral : ${peripheralDevice.describe}')
    ..writeln('Central    : ${centralDevice.describe}')
    ..writeln();

  final runner = _Run(
    peripheralDirectory: peripheralExample.path,
    centralDirectory: centralExample.path,
    peripheralDevice: peripheralDevice,
    centralDevice: centralDevice,
    bonding: options.bonding,
    keepRunning: options.keepRunning,
    manual: options.manual,
    repeat: options.repeat,
  );

  exitCode = await runner.go();
}

/// What the command line asked for.
class _Options {
  _Options({
    required this.peripheralPath,
    required this.peripheralId,
    required this.centralId,
    required this.bonding,
    required this.keepRunning,
    required this.manual,
    required this.repeat,
  });

  factory _Options.parse(List<String> arguments) {
    String? valueOf(String name) {
      final index = arguments.indexOf('--$name');
      if (index == -1 || index + 1 >= arguments.length) return null;
      return arguments[index + 1];
    }

    final repeatArgument = valueOf('repeat');
    final repeat = repeatArgument == null ? 1 : int.tryParse(repeatArgument);
    if (repeat == null || repeat < 1) {
      _fail('--repeat takes a whole number of runs, 1 or more.');
    }

    return _Options(
      peripheralPath: valueOf('peripheral-path') ?? '../flutter_ble_peripheral',
      peripheralId: valueOf('peripheral'),
      centralId: valueOf('central'),
      bonding: arguments.contains('--bonding'),
      keepRunning: arguments.contains('--keep-running'),
      manual: arguments.contains('--manual'),
      repeat: repeat,
    );
  }

  final String peripheralPath;
  final String? peripheralId;
  final String? centralId;
  final bool bonding;
  final bool keepRunning;
  final bool manual;
  final int repeat;
}

/// `flutter` is a batch file on Windows, which cannot be spawned by name.
final _flutter = Platform.isWindows ? 'flutter.bat' : 'flutter';

/// One device `flutter devices` reported.
class _Device {
  _Device(this.id, this.name, this.platform);

  final String id;
  final String name;
  final String platform;

  String get describe => '$name  ($platform)';
}

/// The attached devices BLE can actually run on.
Future<List<_Device>> _listDevices() async {
  final result = await Process.run(_flutter, ['devices', '--machine']);
  if (result.exitCode != 0) {
    _fail('flutter devices failed:\n${result.stderr}');
  }

  final raw = jsonDecode(result.stdout as String) as List<dynamic>;
  return raw
      .cast<Map<String, dynamic>>()
      .map(
        (device) => _Device(
          device['id'] as String,
          device['name'] as String,
          device['targetPlatform'] as String? ?? 'unknown',
        ),
      )
      // A browser has no Bluetooth radio to lend, and a simulator's is fake.
      .where((device) => !device.platform.startsWith('web'))
      .toList();
}

_Device _byId(List<_Device> devices, String id) {
  for (final device in devices) {
    if (device.id == id) return device;
  }
  _fail('No attached device with id $id.');
}

/// Asks which device to use, and keeps asking until the answer is one of them.
_Device _prompt(List<_Device> devices, String question) {
  stdout
    ..writeln()
    ..writeln(question);
  for (var i = 0; i < devices.length; i++) {
    stdout.writeln('  ${i + 1}. ${devices[i].describe}');
  }

  while (true) {
    stdout.write('> ');
    final answer = stdin.readLineSync();
    if (answer == null) _fail('No answer; stopping.');
    final choice = int.tryParse(answer.trim());
    if (choice != null && choice >= 1 && choice <= devices.length) {
      return devices[choice - 1];
    }
    stdout.writeln('Pick a number between 1 and ${devices.length}.');
  }
}

Never _fail(String message) {
  stderr.writeln(message);
  exit(2);
}

/// One check either half, or a `--manual` step, reported.
class _Check {
  _Check(this.side, this.name, this.outcome, this.detail, this.run);

  final String side;
  final String name;
  final String outcome;
  final String detail;
  final int run;
}

/// One `EVENT` line, kept so the `--manual` steps can look back for it.
class _Event {
  _Event(this.side, this.fields);

  final String side;
  final List<String> fields;
}

/// How one launch of the central half ended.
enum _CentralEnd { done, timedOut, exited, mismatch }

/// Launches both halves, follows what they report, and prints the outcome.
class _Run {
  _Run({
    required this.peripheralDirectory,
    required this.centralDirectory,
    required this.peripheralDevice,
    required this.centralDevice,
    required this.bonding,
    required this.keepRunning,
    required this.manual,
    required this.repeat,
  });

  final String peripheralDirectory;
  final String centralDirectory;
  final _Device peripheralDevice;
  final _Device centralDevice;
  final bool bonding;
  final bool keepRunning;
  final bool manual;
  final int repeat;

  final _checks = <_Check>[];
  final _peripheralEvents = <String>[];
  final _events = <_Event>[];
  final _unfinished = <int>[];

  /// The run the checks arriving now belong to.
  var _runIndex = 1;

  /// The platform names each half reports in `READY`, which read better than
  /// Flutter's target platforms in the summary.
  String? _peripheralPlatform;
  String? _centralPlatform;

  /// Why the halves were refused, when they were.
  String? _mismatch;

  /// Where the raw output of each half is kept, for the failures whose
  /// explanation is a native log line rather than the check itself.
  final _logDirectory = Directory('.dart_tool/interop_test');
  final _logs = <String, IOSink>{};

  Process? _peripheral;
  Process? _central;

  /// Runs the pair and answers the exit code the whole thing deserves.
  Future<int> go() async {
    _logDirectory.createSync(recursive: true);
    try {
      final peripheralReady = Completer<bool>();
      _peripheral = await _launch(
        directory: peripheralDirectory,
        device: peripheralDevice,
        label: 'peripheral',
        onLine: (kind, fields) =>
            _onPeripheralLine(kind, fields, peripheralReady),
      );

      stdout.writeln('Starting the peripheral on ${peripheralDevice.name}...');
      final ready = await peripheralReady.future.timeout(
        const Duration(minutes: 5),
        onTimeout: () => false,
      );
      if (_mismatch != null) {
        stderr.writeln(_mismatch);
        return 2;
      }
      if (!ready) {
        stderr.writeln('The peripheral never came up.');
        return 1;
      }
      stdout.writeln('Peripheral is advertising.\n');

      for (var run = 1; run <= repeat; run++) {
        _runIndex = run;
        final last = run == repeat;
        if (repeat > 1) stdout.writeln('Run $run of $repeat');

        final runStart = _events.length;
        final end = await _runCentral(
          label: repeat > 1 ? 'central-$run' : 'central',
          manualSteps: manual && last,
        );
        if (end == _CentralEnd.mismatch) {
          stderr.writeln(_mismatch);
          return 2;
        }
        if (end != _CentralEnd.done) _unfinished.add(run);
        if (end == _CentralEnd.done && manual && last) {
          await _manualSteps(runStart);
        }
        if (!last) {
          await _stop(_central);
          _central = null;
          stdout.writeln();
        }
      }

      _summarise();
      final failed = _checks.where((c) => c.outcome == 'FAIL').length;
      return _unfinished.isEmpty && failed == 0 ? 0 : 1;
    } finally {
      if (!keepRunning) {
        await _stop(_central);
        await _stop(_peripheral);
      } else {
        stdout.writeln('\nBoth apps left running (--keep-running).');
      }
      for (final log in _logs.values) {
        await log.flush();
        await log.close();
      }
      stdout.writeln('Full output of both halves: ${_logDirectory.path}/');
    }
  }

  /// Launches the central half once and waits for it to finish its checks.
  Future<_CentralEnd> _runCentral({
    required String label,
    required bool manualSteps,
  }) async {
    final done = Completer<_CentralEnd>();
    final central = _central = await _launch(
      directory: centralDirectory,
      device: centralDevice,
      label: label,
      extraArguments: [
        if (bonding) '--dart-define=HARNESS_BONDING=true',
        if (manualSteps) '--dart-define=HARNESS_MANUAL=true',
      ],
      onLine: (kind, fields) => _onCentralLine(kind, fields, done),
    );
    // A build that fails ends the process long before any timeout would.
    unawaited(
      central.exitCode.then((_) {
        if (!done.isCompleted) done.complete(_CentralEnd.exited);
      }),
    );

    stdout.writeln('Running the checks on ${centralDevice.name}...\n');
    return await done.future.timeout(
      const Duration(minutes: 15),
      onTimeout: () => _CentralEnd.timedOut,
    );
  }

  /// Starts one half and feeds every `HARNESS|` line it prints to [onLine].
  Future<Process> _launch({
    required String directory,
    required _Device device,
    required String label,
    required void Function(String kind, List<String> fields) onLine,
    List<String> extraArguments = const [],
  }) async {
    final log = File('${_logDirectory.path}/$label.log').openWrite();
    _logs[label] = log;

    final process = await Process.start(
      _flutter,
      [
        'run',
        '-d',
        device.id,
        '-t',
        'lib/interop_harness.dart',
        '--debug',
        ...extraArguments,
      ],
      workingDirectory: directory,
    );

    void consume(Stream<List<int>> stream) {
      stream
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
        log.writeln(line);
        final marker = line.indexOf('HARNESS|');
        if (marker == -1) return;
        final fields = line.substring(marker + 'HARNESS|'.length).split('|');
        if (fields.isEmpty) return;
        onLine(fields.first, fields.sublist(1));
      });
    }

    consume(process.stdout);
    consume(process.stderr);
    return process;
  }

  /// The version a `READY` line names in [field], or 1 for a harness from
  /// before the halves named one.
  static int _versionIn(List<String> fields, int field) =>
      fields.length > field ? int.tryParse(fields[field]) ?? 0 : 1;

  String _mismatchMessage(String half, int version) =>
      'The $half harness speaks protocol $version and this tool speaks '
      '$harnessProtocolVersion. Check out flutter_ble_central and '
      'flutter_ble_peripheral at matching revisions (both on develop, or both '
      'at the release being tested) and run again.';

  void _onPeripheralLine(
    String kind,
    List<String> fields,
    Completer<bool> ready,
  ) {
    switch (kind) {
      case 'READY':
        _peripheralPlatform = fields.firstOrNull;
        final version = _versionIn(fields, 2);
        if (version != harnessProtocolVersion) {
          _mismatch = _mismatchMessage('peripheral', version);
          if (!ready.isCompleted) ready.complete(false);
          return;
        }
        if (!ready.isCompleted) ready.complete(true);
      case 'LAYOUT':
        // What the peripheral says it serves, printed before the run so a
        // failing discovery check can be read against it.
        stdout.writeln('  peripheral serves ${fields.length} '
            'characteristics: ${fields.join(', ')}');
      case 'FATAL':
        stderr.writeln('Peripheral: ${fields.join(' ')}');
        if (!ready.isCompleted) ready.complete(false);
      case 'WAITING':
        _waitOnce('peripheral', fields.join(' '));
      case 'CHECK':
        _addCheck('peripheral', fields);
      case 'EVENT':
        _peripheralEvents.add(fields.join(' '));
        _events.add(_Event('peripheral', fields));
    }
  }

  void _onCentralLine(
    String kind,
    List<String> fields,
    Completer<_CentralEnd> done,
  ) {
    switch (kind) {
      case 'READY':
        _centralPlatform = fields.firstOrNull;
        final version = _versionIn(fields, 1);
        if (version != harnessProtocolVersion && !done.isCompleted) {
          _mismatch = _mismatchMessage('central', version);
          done.complete(_CentralEnd.mismatch);
        }
      case 'CHECK':
        _addCheck('central', fields);
      case 'WAITING':
        _waitOnce('central', fields.join(' '));
      case 'FATAL':
        stderr.writeln('Central: ${fields.join(' ')}');
      case 'EVENT':
        _events.add(_Event('central', fields));
      case 'DONE':
        if (!done.isCompleted) done.complete(_CentralEnd.done);
    }
  }

  void _addCheck(String side, List<String> fields) {
    if (fields.length < 3) return;
    final detail = fields.sublist(2).join('|');
    _record(_Check(side, fields[0], fields[1], detail, _runIndex));
  }

  void _record(_Check check) {
    _checks.add(check);
    stdout.writeln(
      '  ${_mark(check.outcome)} ${check.side.padRight(10)} '
      '${check.name.padRight(38)} ${check.detail}',
    );
  }

  /// Says once, per half, that it is waiting on someone at the device.
  final _waiting = <String>{};

  void _waitOnce(String half, String message) {
    if (!_waiting.add(half)) return;
    stdout.writeln('  ...$half: $message');
  }

  static String _mark(String outcome) => switch (outcome) {
        'PASS' => '✓',
        'FAIL' => '✗',
        'SKIP' => '–',
        _ => 'i',
      };

  /// Lines typed at this terminal, read only once `--manual` needs them.
  late final Stream<String> _typed = stdin
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .asBroadcastStream();

  /// Shows [instruction] and waits for Enter. Answers false when the operator
  /// skipped it with s, or never answered.
  Future<bool> _ask(String instruction) async {
    stdout.write('\n  $instruction, then press Enter (s to skip): ');
    try {
      final answer = await _typed.first.timeout(promptTimeout);
      return answer.trim().toLowerCase() != 's';
    } on Object {
      stdout.writeln('\n  No answer; skipping.');
      return false;
    }
  }

  /// Waits up to [timeout] for an event from [side], reported since the event
  /// at index [since], that passes [test].
  Future<List<String>?> _waitFor(
    String side,
    bool Function(List<String> fields) test,
    Duration timeout, {
    required int since,
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      for (final event in _events.skip(since)) {
        if (event.side == side && test(event.fields)) return event.fields;
      }
      if (DateTime.now().isAfter(deadline)) return null;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }

  static bool _linkUp(List<String> f) =>
      f.length > 1 && f[0] == 'link' && f[1] == 'up';

  static bool _linkDown(List<String> f) =>
      f.length > 2 && f[0] == 'link' && f[1] == 'down';

  void _manual(String name, String outcome, String detail) =>
      _record(_Check('manual', name, outcome, detail, _runIndex));

  void _skipManual(List<String> names, String why) {
    for (final name in names) {
      _manual(name, 'SKIP', why);
    }
  }

  /// Bluetooth turned off and on again by hand, on the peripheral and then on
  /// the central, while the central keeps a link up whenever it can.
  ///
  /// The central half reports the link going down and coming back as events,
  /// and the peripheral half reports its state and whether it advertised again;
  /// the checks are made here, from those, against the moment each prompt was
  /// shown, since the operator may act before pressing Enter.
  Future<void> _manualSteps(int runStart) async {
    stdout.writeln('\nManual steps. Leave both apps in the foreground.');

    const peripheralSteps = [
      'manual.peripheralOff.centralDisconnected',
      'manual.peripheralOff.peripheralState',
      'manual.peripheralOn.advertising',
      'manual.peripheralOn.centralReconnected',
    ];
    const centralSteps = [
      'manual.centralOff.centralDisconnected',
      'manual.centralOff.centralState',
      'manual.centralOn.centralReconnected',
    ];

    final up = await _waitFor(
      'central',
      _linkUp,
      const Duration(seconds: 90),
      since: runStart,
    );
    if (up == null) {
      _manual('manual.linkUp', 'FAIL', 'the central never brought a link up');
      _skipManual([...peripheralSteps, ...centralSteps], 'no link to break');
      return;
    }
    _manual('manual.linkUp', 'PASS', up.length > 2 ? up[2] : 'up');

    // The peripheral's radio.
    var mark = _events.length;
    if (!await _ask('Turn Bluetooth OFF on the PERIPHERAL '
        '(${peripheralDevice.name})')) {
      _skipManual(peripheralSteps, 'skipped');
    } else {
      final down = await _waitFor(
        'central',
        _linkDown,
        const Duration(seconds: 30),
        since: mark,
      );
      _manual(
        'manual.peripheralOff.centralDisconnected',
        down != null && down[2] == 'disconnected' ? 'PASS' : 'FAIL',
        down == null
            ? 'the central reported nothing within 30s'
            : 'link down: ${down[2]}',
      );
      final off = await _waitFor(
        'peripheral',
        (f) =>
            f.length > 1 &&
            f[0] == 'state' &&
            (f[1] == 'poweredOff' || f[1] == 'idle'),
        const Duration(seconds: 30),
        since: mark,
      );
      _manual(
        'manual.peripheralOff.peripheralState',
        off != null ? 'PASS' : 'FAIL',
        off != null ? off[1] : 'no poweredOff or idle state within 30s',
      );

      mark = _events.length;
      if (!await _ask('Turn Bluetooth back ON on the PERIPHERAL')) {
        _skipManual(peripheralSteps.sublist(2), 'skipped');
      } else {
        final back = await _waitFor(
          'peripheral',
          (f) => f.isNotEmpty && f[0] == 'radio_back',
          const Duration(seconds: 60),
          since: mark,
        );
        final started = back != null &&
            back.length > 2 &&
            back[1] == 'started' &&
            back[2] == 'ready';
        _manual(
          'manual.peripheralOn.advertising',
          started ? 'PASS' : 'FAIL',
          back == null
              ? 'the peripheral never started again within 60s'
              : back.sublist(1).join(' '),
        );
        final again = await _waitFor(
          'central',
          _linkUp,
          const Duration(seconds: 90),
          since: mark,
        );
        _manual(
          'manual.peripheralOn.centralReconnected',
          again != null ? 'PASS' : 'FAIL',
          again != null ? 'connected and echoed' : 'no link within 90s',
        );
      }
    }

    // The central's radio, which needs a link to break.
    final lastLink = _events.lastWhereOrNull(
      (e) =>
          e.side == 'central' &&
          e.fields.firstOrNull == 'link' &&
          e.fields.length > 1 &&
          e.fields[1] != 'retrying',
    );
    if (lastLink == null || !_linkUp(lastLink.fields)) {
      _skipManual(centralSteps, 'no link to break');
      return;
    }

    mark = _events.length;
    if (!await _ask('Turn Bluetooth OFF on the CENTRAL '
        '(${centralDevice.name})')) {
      _skipManual(centralSteps, 'skipped');
      return;
    }
    final down = await _waitFor(
      'central',
      _linkDown,
      const Duration(seconds: 30),
      since: mark,
    );
    _manual(
      'manual.centralOff.centralDisconnected',
      down != null && down[2] == 'disconnected' ? 'PASS' : 'FAIL',
      down == null
          ? 'the central reported nothing within 30s'
          : down[2] == 'disconnected'
              ? 'disconnected'
              : 'the radio went off but the connection was never reported '
                  'disconnected',
    );
    final off = await _waitFor(
      'central',
      (f) => f.length > 1 && f[0] == 'centralState' && f[1] == 'poweredOff',
      const Duration(seconds: 30),
      since: mark,
    );
    _manual(
      'manual.centralOff.centralState',
      off != null ? 'PASS' : 'FAIL',
      off != null ? 'poweredOff' : 'no poweredOff state within 30s',
    );
    final seen = [
      for (final event in _events.skip(mark))
        if (event.side == 'peripheral' && event.fields.firstOrNull == 'state')
          event.fields[1],
    ];
    _manual(
      'manual.centralOff.peripheralSaw',
      'INFO',
      seen.isEmpty ? 'no state change' : seen.join(' -> '),
    );

    mark = _events.length;
    if (!await _ask('Turn Bluetooth back ON on the CENTRAL')) {
      _skipManual(centralSteps.sublist(2), 'skipped');
      return;
    }
    final again = await _waitFor(
      'central',
      _linkUp,
      const Duration(seconds: 90),
      since: mark,
    );
    _manual(
      'manual.centralOn.centralReconnected',
      again != null ? 'PASS' : 'FAIL',
      again != null ? 'connected and echoed' : 'no link within 90s',
    );
  }

  void _summarise() {
    int count(Iterable<_Check> checks, String outcome) =>
        checks.where((c) => c.outcome == outcome).length;

    final failed = _checks.where((c) => c.outcome == 'FAIL').toList();
    if (failed.isNotEmpty) {
      stdout.writeln('\nFailed:');
      for (final check in failed) {
        final run = repeat > 1 ? 'run ${check.run}, ' : '';
        stdout.writeln('  $run${check.side} ${check.name}: ${check.detail}');
      }
    }

    // The tail only: a burst alone is a hundred lines, and the log has all.
    if (_peripheralEvents.isNotEmpty) {
      const shown = 30;
      stdout.writeln('\nWhat the peripheral saw last:');
      if (_peripheralEvents.length > shown) {
        stdout.writeln('  (${_peripheralEvents.length - shown} earlier ones '
            'are in peripheral.log)');
      }
      for (final event in _peripheralEvents.skip(
        _peripheralEvents.length > shown ? _peripheralEvents.length - shown : 0,
      )) {
        stdout.writeln('  $event');
      }
    }

    for (final run in _unfinished) {
      stdout.writeln(
        '\nThe central${repeat > 1 ? ' in run $run' : ''} never reported '
        'finishing, so its checks are whatever it managed before it stopped.',
      );
    }

    if (repeat > 1) {
      stdout.writeln();
      for (var run = 1; run <= repeat; run++) {
        final checks = _checks.where((c) => c.run == run);
        stdout.writeln('  run $run: ${count(checks, 'PASS')} passed, '
            '${count(checks, 'FAIL')} failed, '
            '${count(checks, 'SKIP')} skipped');
      }
    }

    final pair = '${_peripheralPlatform ?? peripheralDevice.platform} -> '
        '${_centralPlatform ?? centralDevice.platform}';
    final runs = repeat > 1 ? ' over $repeat runs' : '';
    stdout
      ..writeln()
      ..writeln('$pair: ${count(_checks, 'PASS')} passed, ${failed.length} '
          'failed, ${count(_checks, 'SKIP')} skipped$runs');
  }

  /// Asks `flutter run` to quit, and kills it if it will not.
  Future<void> _stop(Process? process) async {
    if (process == null) return;
    try {
      process.stdin.writeln('q');
      await process.stdin.flush();
    } on Object {
      // Already gone.
    }
    await process.exitCode.timeout(
      const Duration(seconds: 20),
      onTimeout: () {
        process.kill();
        return -1;
      },
    );
  }
}

extension<T> on Iterable<T> {
  T? lastWhereOrNull(bool Function(T element) test) {
    T? found;
    for (final element in this) {
      if (test(element)) found = element;
    }
    return found;
  }
}

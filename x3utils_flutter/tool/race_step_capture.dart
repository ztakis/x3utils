// ignore_for_file: avoid_print
//
// Diagnostic ONLY. Launcher for test/hardware/race_step_capture_test.dart,
// which runs under flutter_tester because the shared swdart transport layer
// includes Flutter's Android USB-host code.
//
// Power-race attach, then run the firmware in time slices, dumping SRAM after
// each, to find where the key is in RAM while SWD still answers. Read-only on
// flash and options; power-cycle the board afterwards.
//
//   dart run tool/race_step_capture.dart <out dir> [--slice-ms 5] [--max-ms 3000] [--no-stop]
//
// Start it, THEN power the scooter on; the race retries until it catches.
import 'dart:io';

const _usage =
    'Usage: dart run tool/race_step_capture.dart <out dir> '
    '[--slice-ms 5] [--max-ms 3000] [--no-stop]';

Future<void> main(List<String> args) async {
  String? outDir;
  var sliceMs = 5;
  var maxMs = 3000;
  var stopOnKey = true;
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    switch (a) {
      case '--slice-ms' || '--max-ms':
        final v = i + 1 < args.length ? int.tryParse(args[++i]) : null;
        if (v == null || v <= 0) return _fail();
        if (a == '--slice-ms') {
          sliceMs = v;
        } else {
          maxMs = v;
        }
      case '--no-stop':
        stopOnKey = false;
      default:
        if (a.startsWith('-') || outDir != null) return _fail();
        outDir = a;
    }
  }
  if (outDir == null) return _fail();

  final process = await Process.start(
    Platform.isWindows ? 'flutter.bat' : 'flutter',
    [
      'test',
      'test/hardware/race_step_capture_test.dart',
      '--dart-define=X3UTILS_RACE_STEP=true',
      '--dart-define=X3UTILS_RACE_STEP_OUT=${Directory(outDir).absolute.path}',
      '--dart-define=X3UTILS_RACE_STEP_SLICE_MS=$sliceMs',
      '--dart-define=X3UTILS_RACE_STEP_MAX_MS=$maxMs',
      '--dart-define=X3UTILS_RACE_STEP_STOP_ON_KEY=$stopOnKey',
    ],
    mode: ProcessStartMode.inheritStdio,
  );
  exitCode = await process.exitCode;
}

void _fail() {
  stderr.writeln(_usage);
  exitCode = 64;
}

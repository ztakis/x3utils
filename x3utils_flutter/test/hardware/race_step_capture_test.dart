// Diagnostic hardware test — not part of the product build or the normal suite.
//
// Power-race attach, then run the firmware in short time slices: after each
// slice halt, read PC and the whole SRAM, save it, and report whether the
// runtime identity and a ZP key slot are present. Stops when SWD stops
// answering (the firmware remapped the debug pins), when the highest ZP slot
// is a key candidate (unless --no-stop), on a core lockup, or at the time
// budget.
//
// Purpose (BTS plan, "RAM capture when Default SWD is disabled"): find the
// window where the key is already in RAM but SWD is still alive.
//
// Read-only on flash and options. It writes only debug registers (DHCSR
// halt/run, DBGMCU watchdog freeze). Power-cycle the board afterwards.
//
// Use the launcher from the package root:
//   dart run tool/race_step_capture.dart <out dir> [--slice-ms 5] [--max-ms 3000] [--no-stop]
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:x3utils_flutter/engine/sram_identity.dart';
import 'package:x3utils_flutter/engine/swd/swd.dart';

const _confirmed = bool.fromEnvironment('X3UTILS_RACE_STEP');
const _outRoot = String.fromEnvironment('X3UTILS_RACE_STEP_OUT');
const _sliceMs = int.fromEnvironment(
  'X3UTILS_RACE_STEP_SLICE_MS',
  defaultValue: 5,
);
const _maxMs = int.fromEnvironment(
  'X3UTILS_RACE_STEP_MAX_MS',
  defaultValue: 3000,
);
const _stopOnKey = bool.fromEnvironment(
  'X3UTILS_RACE_STEP_STOP_ON_KEY',
  defaultValue: true,
);

const _sramBase = 0x20000000;
const _dbgkey = 0xa05f0000;
const _cDebugen = 1 << 0;
const _cHalt = 1 << 1;
const _sLockup = 1 << 19;
const _sResetSt = 1 << 25;
const _pc = 15;

String _h32(int v) => '0x${v.toRadixString(16).padLeft(8, '0').toUpperCase()}';
String _h16(int v) => '0x${v.toRadixString(16).padLeft(4, '0').toUpperCase()}';

Future<void> _run() async {
  final stamp = DateTime.now()
      .toIso8601String()
      .substring(0, 19)
      .replaceAll(':', '-')
      .replaceAll('T', '_');
  final outDir = Directory(p.join(_outRoot, 'step_$stamp'))
    ..createSync(recursive: true);
  final log = File(p.join(outDir.path, 'step_log.txt')).openWrite();
  void out(String line) {
    // Live progress must be visible in flutter test output.
    // ignore: avoid_print
    print(line);
    log.writeln(line);
  }

  out(
    '== race step capture: slice $_sliceMs ms, max $_maxMs ms, '
    'stop on key $_stopOnKey ==',
  );
  out('out: ${outDir.path}');

  final probe = Probe();
  probe.onLog((line) => out('  $line'));
  probe.onRace((e) {
    if (e.attempt % 50 == 0) {
      out('  [race] attempt ${e.attempt} ${e.tier.name}');
    }
  });

  var slice = 0;
  var ranMs = 0;
  String? lastSaved;
  try {
    out('Power the scooter on now.');
    final target = await probe.connect(ConnectMode.attachRace);
    final sramBytes = target.sramBytes;
    if (sramBytes <= 0) throw SwdException('target SRAM size unknown');
    final core = probe.core;
    final dbg = probe.debugProbe;
    out('slice | ran ms | PC | flags | identity | ZP slots (low -> high)');

    // Slice 0 is the catch point itself.
    for (;;) {
      final status = await dbg.readDebugReg(dhcsr);
      final pc = await dbg.readReg(_pc);
      final ram = await probe.readMemory(_sramBase, sramBytes);
      final name = 'slice_${slice.toString().padLeft(3, '0')}_RAM.bin';
      await File(p.join(outDir.path, name)).writeAsBytes(ram, flush: true);
      lastSaved = name;

      final flags = [
        if (status & _sLockup != 0) 'LOCKUP',
        if (status & _sResetSt != 0 || core.sawCoreResetSinceResume) 'RESET',
      ];
      core.sawCoreResetSinceResume = false;
      final identity = SramIdentityParser.parse(ram).verdict.name;
      final slots = SramKeySlotParser.find(ram);
      final zp = slots.isEmpty
          ? 'none'
          : slots
                .map((s) => '${_h16(s.offset)} ${s.slotClass.name}')
                .join(', ');
      out(
        '${slice.toString().padLeft(3)} | ${ranMs.toString().padLeft(5)} | '
        '${_h32(pc)} | ${flags.isEmpty ? '-' : flags.join('+')} | '
        '$identity | $zp',
      );

      if (_stopOnKey &&
          slots.isNotEmpty &&
          slots.last.slotClass == SramKeySlotClass.candidate) {
        out('STOP: highest ZP slot is a key candidate ($name).');
        break;
      }
      if (status & _sLockup != 0) {
        out('STOP: core locked up (a fault the firmware cannot handle).');
        break;
      }
      if (ranMs >= _maxMs) {
        out('STOP: time budget reached.');
        break;
      }

      // Run one slice with interrupts live, then halt again. Timer resolution
      // makes the real run time coarser than the slice; the stopwatch records
      // what actually elapsed between the run and halt writes.
      final watch = Stopwatch()..start();
      await dbg.writeDebugReg(dhcsr, _dbgkey | _cDebugen);
      await Future<void>.delayed(const Duration(milliseconds: _sliceMs));
      await dbg.writeDebugReg(dhcsr, _dbgkey | _cDebugen | _cHalt);
      ranMs += watch.elapsedMilliseconds;
      await core.waitHalted(500);
      slice++;
    }
  } catch (e) {
    out(
      'SWD LOST / FAILED after slice $slice (~$ranMs ms run): $e\n'
      'Last saved: ${lastSaved ?? 'none'}',
    );
  } finally {
    await probe.disconnect();
    await log.flush();
    await log.close();
  }
}

void main() {
  test(
    'Power-race step capture',
    _run,
    skip: _confirmed && _outRoot.isNotEmpty
        ? false
        : 'requires the race_step_capture.dart launcher',
    timeout: Timeout.none,
  );
}

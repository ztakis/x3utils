import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:x3utils_flutter/engine/sram_identity.dart';

const _extraSuffix = '_EXTRA.json';
final _sessionName = RegExp(
  r'^dump_(\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2})_EXTRA\.json$',
  caseSensitive: false,
);
final _sha256Hex = RegExp(r'^[0-9a-f]{64}$', caseSensitive: false);

Future<void> main(List<String> args) async {
  if (args.length != 1) {
    stderr.writeln(
      'Usage\n  dart run tool/extra_backup_debug.dart <directory or _EXTRA.json>',
    );
    exitCode = 64;
    return;
  }

  final List<File> sidecars;
  try {
    final path = args.single;
    sidecars = Directory(path).existsSync()
        ? Directory(path)
              .listSync(followLinks: false)
              .whereType<File>()
              .where(_isExtraSidecar)
              .toList()
        : [
            File(path),
          ].where(_isExtraSidecar).where((file) => file.existsSync()).toList();
  } on FileSystemException {
    stderr.writeln('Could not list EXTRA sidecars.');
    exitCode = 1;
    return;
  }

  if (sidecars.isEmpty) {
    stderr.writeln('No _EXTRA.json sidecars found.');
    exitCode = 1;
    return;
  }

  sidecars.sort((a, b) => a.path.compareTo(b.path));
  for (var i = 0; i < sidecars.length; i++) {
    final sidecar = sidecars[i];
    final session =
        _sessionName.firstMatch(p.basename(sidecar.path))?.group(1) ??
        'Session ${i + 1}';
    final result = await _inspect(sidecar);
    stdout.writeln('$session | ${result.mode} | ${result.status}');
    if (!result.verified) exitCode = 1;
  }
}

/// ZP key slots in address order as `offset class[=flash field]`; the last is
/// the highest (the slot the firmware uses). Key bytes are never printed.
String _zpSummary(List<int> ram, List<int>? flash) {
  final slots = SramKeySlotParser.find(ram);
  if (slots.isEmpty) return 'ZP none';
  final parts = [
    for (final slot in slots)
      '0x${slot.offset.toRadixString(16).toUpperCase().padLeft(4, '0')} '
          '${slot.slotClass.name}${_flashMatch(slot.bytes, flash)}',
  ];
  return 'ZP ${parts.join(', ')}';
}

/// `=tea0x1420` / `=xtea0x1440` when the slot equals that flash field,
/// `=noflash` when there is no sibling dump. Uniform fields never match.
String _flashMatch(List<int> slot, List<int>? flash) {
  if (flash == null) return '=noflash';
  for (final (field, name) in const [
    (0x1420, 'tea0x1420'),
    (0x1440, 'xtea0x1440'),
  ]) {
    if (flash.length < field + 16) continue;
    final key = flash.sublist(field, field + 16);
    if (key.toSet().length == 1) continue;
    if (Iterable.generate(16).every((i) => key[i] == slot[i])) return '=$name';
  }
  return '';
}

bool _isExtraSidecar(File file) =>
    file.path.toLowerCase().endsWith(_extraSuffix.toLowerCase());

Future<({String mode, String status, bool verified})> _inspect(
  File sidecar,
) async {
  var mode = 'Unknown mode';
  try {
    final metadata = jsonDecode(await sidecar.readAsString());
    if (metadata is! Map<String, Object?> ||
        metadata['kind'] != 'x3utilsExtraBackup') {
      throw const FormatException();
    }
    final capture = metadata['capture'];
    if (capture is! Map<String, Object?>) throw const FormatException();

    mode = switch (capture['connectionMode']) {
      'defaultSwd' => 'Default SWD',
      'powerRace' => 'Power-race',
      'cloneC45' => 'C45 Clone',
      'genuineC45' => 'C45 Genuine',
      _ => mode,
    };

    // Derive the sibling path locally. A sidecar may have been moved or edited.
    final stem = sidecar.path.substring(
      0,
      sidecar.path.length - _extraSuffix.length,
    );
    final snapshot = File('${stem}_RAM.bin');
    final returnedBytes = capture['sramBytesReturned'];
    if (!await snapshot.exists()) {
      final status = switch (returnedBytes) {
        int count when count > 0 => 'snapshot file missing ($count B recorded)',
        _ when capture['sramAttempted'] == false => 'SRAM read not attempted',
        _ => 'no SRAM snapshot recorded',
      };
      return (mode: mode, status: status, verified: false);
    }

    final target = metadata['target'];
    final expectedBytes =
        (target is Map ? target['sramBytes'] : null) ?? returnedBytes;
    if (expectedBytes is! int || expectedBytes <= 0) {
      return (
        mode: mode,
        status: 'expected snapshot size unavailable',
        verified: false,
      );
    }

    final length = await snapshot.length();
    if (length != expectedBytes) {
      return (
        mode: mode,
        status: 'size mismatch ($length B, expected $expectedBytes B)',
        verified: false,
      );
    }
    if (returnedBytes is int && returnedBytes != length) {
      return (
        mode: mode,
        status: 'size mismatch ($length B, sidecar recorded $returnedBytes B)',
        verified: false,
      );
    }

    final expectedHash = capture['sramSha256'];
    if (expectedHash is! String || !_sha256Hex.hasMatch(expectedHash)) {
      return (
        mode: mode,
        status: 'snapshot SHA-256 missing or invalid',
        verified: false,
      );
    }
    final ramBytes = await snapshot.readAsBytes();
    if (sha256.convert(ramBytes).toString() != expectedHash.toLowerCase()) {
      return (mode: mode, status: 'snapshot SHA-256 mismatch', verified: false);
    }

    // Re-scanned from the RAM file, so pre-2.2.1 sidecars get the column too.
    final flash = File('$stem.bin');
    final flashBytes = await flash.exists() ? await flash.readAsBytes() : null;
    final zp = _zpSummary(ramBytes, flashBytes);

    final ram = metadata['ram'];
    final identity = switch (ram is Map ? ram['verdict'] : null) {
      'identified' => 'identity decoded',
      'notFound' => 'identity not decoded',
      'conflicting' => 'conflicting identity',
      _ => 'identity status unavailable',
    };
    return (
      mode: mode,
      status: 'verified $length B, $identity | $zp',
      verified: true,
    );
  } on FormatException {
    // A JSON error can include the source text, which may contain identity data.
    return (mode: mode, status: 'invalid EXTRA sidecar', verified: false);
  } on FileSystemException {
    return (
      mode: mode,
      status: 'could not read capture files',
      verified: false,
    );
  }
}

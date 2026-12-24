import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:daravel_native/src/hook/core_pins.dart';
import 'package:daravel_native/src/hook/core_release.dart';

/// Pins the package to a release of the native core, or checks the pins:
///
///     dart run tool/pin_core.dart <version>   # writes core_pins.dart
///     dart run tool/pin_core.dart --check     # CI, and before a release
///
/// in this directory, with GitHub's `gh` signed in. Both fetch the files of
/// the release `native-core-v<version>`, compare them with its SHA256SUMS,
/// and let `gh attestation verify` say that each was built by
/// .github/workflows/native-core.yml, on GitHub's own runners, from that
/// tag and from the commit it names now: a tag that was moved after the
/// build is refused. A file somebody built and uploaded by hand has no such attestation
/// and is refused. native/RELEASING.md says when to run it.
Future<void> main(List<String> args) async {
  exitCode = await pinCore(args, pinned: corePins);
}

const String _repository = 'daravel-dev/daravel';
const String pinsFile = 'lib/src/hook/core_pins.dart';

typedef Gh = Future<ProcessResult> Function(List<String> arguments);

Future<int> pinCore(
  List<String> args, {
  required CorePins? pinned,
  Gh gh = _gh,
  String pinsPath = pinsFile,
}) async {
  final check = args.length == 1 && args.single == '--check';
  if (args.length != 1 ||
      (!check && !RegExp(r'^\d+\.\d+\.\d+$').hasMatch(args.single))) {
    stderr.writeln('Usage: dart run tool/pin_core.dart <version> | --check');
    return 64;
  }
  if (check && pinned == null) {
    stdout.writeln('No release of the native core is pinned.');
    return 0;
  }
  final version = check ? pinned!.version : args.single;
  final tag = 'native-core-v$version';
  final directory = Directory.systemTemp.createTempSync('pin_core_');
  try {
    Future<String?> answer(List<String> arguments) async {
      final result = await gh(arguments);
      if (result.exitCode == 0) return '${result.stdout}'.trim();
      stderr.writeln('gh ${arguments.join(' ')}\n${result.stderr}');
      return null;
    }

    Future<bool> run(List<String> arguments) async =>
        await answer(arguments) != null;

    final commit = await answer([
      'api',
      'repos/$_repository/commits/refs/tags/$tag',
      '--jq=.sha',
    ]);
    if (commit == null) return 1;
    if (!RegExp(r'^[0-9a-f]{40}$').hasMatch(commit)) {
      stderr.writeln('GitHub names no commit for $tag: "$commit".');
      return 1;
    }

    final names = {
      for (final target in CorePins.targets) target: CorePins.fileName(target),
    };
    if (!await run([
      'release',
      'download',
      tag,
      '--repo=$_repository',
      '--dir=${directory.path}',
      '--pattern=SHA256SUMS',
      for (final name in names.values) '--pattern=$name',
    ])) {
      return 1;
    }
    final listed = {
      for (final line in File('${directory.path}/SHA256SUMS').readAsLinesSync())
        if (RegExp(r'^([0-9a-f]{64}) [ *](\S+)$').firstMatch(line)
            case final match?)
          match[2]!: match[1]!,
    };
    final sums = <String, String>{};
    for (final MapEntry(key: target, value: name) in names.entries) {
      final file = File('${directory.path}/$name');
      if (!file.existsSync()) {
        stderr.writeln('$tag has no $name.');
        return 1;
      }
      final sum = sha256.convert(file.readAsBytesSync()).toString();
      if (listed[name] != sum) {
        stderr.writeln('$name is $sum, and SHA256SUMS says ${listed[name]}.');
        return 1;
      }
      if (!await run([
        'attestation',
        'verify',
        file.path,
        '--repo=$_repository',
        '--signer-workflow=$_repository/.github/workflows/native-core.yml',
        '--source-ref=refs/tags/$tag',
        '--source-digest=$commit',
        '--deny-self-hosted-runners',
      ])) {
        stderr.writeln(
          '$name was not built by CI from $tag at $commit: refused.',
        );
        return 1;
      }
      sums[target] = sum;
      stdout.writeln('$sum  $name: built by CI from $tag at $commit');
    }
    final text = _render(version, sums);
    final file = File(pinsPath);
    if (!check) {
      file.writeAsStringSync(text);
      stdout.writeln('$pinsPath is pinned to $tag.');
      return 0;
    }
    if (file.readAsStringSync().replaceAll('\r\n', '\n') == text) return 0;
    stderr.writeln(
      '$pinsPath is not what `dart run tool/pin_core.dart $version` writes.',
    );
    return 1;
  } finally {
    directory.deleteSync(recursive: true);
  }
}

Future<ProcessResult> _gh(List<String> arguments) =>
    Process.run('gh', arguments);

String _render(String version, Map<String, String> sums) {
  final text = StringBuffer('''
// Written by tool/pin_core.dart from a release of the binaries that CI
// built and attested (native/RELEASING.md). Not by hand.

import 'core_release.dart';

/// The released library this version of the package fetches.
// `null` before the first release.
// ignore: unnecessary_nullable_for_final_variable_declarations
const CorePins? corePins = CorePins(
  version: '$version',
  sums: {
''');
  sums.forEach((target, sum) {
    // As `dart format` breaks the line.
    text.write("    '$target':\n        '$sum',\n");
  });
  return (text..write('  },\n);\n')).toString();
}

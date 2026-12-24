// The pins are written only from files that CI attested.
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:daravel_native/src/hook/core_release.dart';
import 'package:test/test.dart';

import '../../tool/pin_core.dart';

void main() {
  late Directory directory;
  late String pins;
  late List<List<String>> calls;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('pin_core_test_');
    addTearDown(() => directory.deleteSync(recursive: true));
    pins = '${directory.path}/core_pins.dart';
    calls = [];
  });

  String content(String target) => 'library of $target';
  String sum(String target) => '${sha256.convert(content(target).codeUnits)}';
  final right = CorePins(
    version: '1.2.3',
    sums: {for (final target in CorePins.targets) target: sum(target)},
  );

  final built = 'a' * 40;

  /// A `gh` with a release built from [built], of which [missing] has no
  /// file, [altered] another one than SHA256SUMS says, and [byHand] no
  /// attestation; its tag is at [tagged] now.
  Gh gh({String? missing, String? altered, String? byHand, String? tagged}) =>
      (args) async {
        calls.add(args);
        if (args.first == 'api') {
          expect(
            args[1],
            'repos/daravel-dev/daravel/commits/refs/tags/native-core-v1.2.3',
          );
          return ProcessResult(0, 0, '${tagged ?? built}\n', '');
        } else if (args.first == 'release') {
          final to = args
              .singleWhere((arg) => arg.startsWith('--dir='))
              .substring('--dir='.length);
          File('$to/SHA256SUMS').writeAsStringSync(
            [
              for (final target in CorePins.targets)
                '${sum(target)}  ${CorePins.fileName(target)}\n',
            ].join(),
          );
          for (final target in CorePins.targets) {
            if (target == missing) continue;
            File('$to/${CorePins.fileName(target)}').writeAsStringSync(
              target == altered ? 'something else' : content(target),
            );
          }
        } else if (byHand != null && args[2].contains(byHand) ||
            !args.contains('--source-digest=$built')) {
          return ProcessResult(0, 1, '', 'no attestations found');
        }
        return ProcessResult(0, 0, '', '');
      };

  test('writes the sums of a release whose files are all attested', () async {
    expect(await pinCore(['1.2.3'], pinned: null, gh: gh(), pinsPath: pins), 0);
    final text = File(pins).readAsStringSync();
    expect(text, contains("version: '1.2.3'"));
    for (final target in CorePins.targets) {
      expect(text, contains("'$target':\n        '${sum(target)}'"));
    }
    final verified = calls.where((call) => call.first == 'attestation');
    expect(verified, hasLength(CorePins.targets.length));
    for (final call in verified) {
      expect(call, contains('--source-ref=refs/tags/native-core-v1.2.3'));
      expect(
        call,
        contains(
          '--signer-workflow=daravel-dev/daravel/.github/workflows/'
          'native-core.yml',
        ),
      );
    }

    // What it wrote is formatted, and is what --check wants.
    final formatted = await Process.run(Platform.resolvedExecutable, [
      'format',
      '--output=none',
      '--set-exit-if-changed',
      pins,
    ]);
    expect(formatted.exitCode, 0);
    expect(
      await pinCore(['--check'], pinned: right, gh: gh(), pinsPath: pins),
      0,
    );
    File(pins).writeAsStringSync(text.replaceFirst(sum('linux-x64'), '0' * 64));
    expect(
      await pinCore(['--check'], pinned: right, gh: gh(), pinsPath: pins),
      1,
    );
  });

  test('writes nothing when a file is missing, is not the one of SHA256SUMS '
      'or was not built by CI, or when the tag was moved', () async {
    for (final release in [
      gh(missing: 'macos-x64'),
      gh(altered: 'linux-arm64'),
      gh(byHand: 'linux-x64'),
      gh(tagged: 'b' * 40),
      gh(tagged: ''),
    ]) {
      expect(
        await pinCore(['1.2.3'], pinned: null, gh: release, pinsPath: pins),
        1,
      );
      expect(File(pins).existsSync(), isFalse);
    }
  });

  test(
    '--check without pins passes, and other arguments are refused',
    () async {
      expect(await pinCore(['--check'], pinned: null, gh: gh()), 0);
      expect(await pinCore([], pinned: null, gh: gh()), 64);
      expect(await pinCore(['v1.2.3'], pinned: null, gh: gh()), 64);
      expect(calls, isEmpty);
    },
  );
}

@TestOn('vm')
library;

import 'dart:io';

import 'package:daravel_reverb_client/daravel_reverb_client.dart';
import 'package:test/test.dart';

void main() {
  test('reverbClientVersion is the version of the package', () {
    final version = RegExp(
      r'^version:\s*(\S+)',
      multiLine: true,
    ).firstMatch(File('pubspec.yaml').readAsStringSync());
    expect(reverbClientVersion, version?.group(1));
    // `tool/release.dart` sets it there.
    expect(
      File('lib/src/version.dart').readAsStringSync(),
      contains("'$reverbClientVersion'"),
    );
  });
}

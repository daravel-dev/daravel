import 'dart:io';

import 'package:daravel_native/src/version.dart';
import 'package:test/test.dart';

/// What `dartisan doctor` prints is what the package is.
void main() {
  final pubspec = File('pubspec.yaml').readAsStringSync();

  test('the version is that of the pubspec', () {
    expect(pubspec, contains('\nversion: $daravelNativeVersion\n'));
  });

  test("the backend's versions are those of the pubspec", () {
    expect(pubspec, contains("\n  relic_native: '$relicNativeVersions'\n"));
  });
}

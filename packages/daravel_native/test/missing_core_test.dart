// What a server says that is to run on the native core and has no library of
// it: what to write, or that writing it changes nothing.
import 'dart:ffi';

import 'package:daravel_native/src/core/transport.dart';
import 'package:daravel_native/src/hook/core_release.dart';
import 'package:test/test.dart';

void main() {
  final pins = CorePins(version: '9.9.9', sums: {'linux-x64': '0' * 64});

  test('there is a library for the platform: nobody asked for it', () {
    final reason = CoreTransport.missing(abi: Abi.linuxX64, pins: pins);
    expect(reason, contains('only when the application asks for it'));
    expect(reason, contains('`core: true`'));
    expect(reason, contains('`hooks: user_defines: daravel_native:`'));
    expect(reason, contains('pubspec.yaml'));
    expect(reason, contains('dart build cli'));
    expect(reason, isNot(contains('no released library')));
  });

  test('there is none for the platform: `core: true` changes nothing', () {
    for (final (abi, name) in [
      (Abi.linuxArm64, 'linux-arm64'),
      (Abi.windowsX64, 'windows-x64'),
    ]) {
      final reason = CoreTransport.missing(abi: abi, pins: pins);
      expect(reason, contains('no released library for $name'));
      expect(reason, contains('`core: true` adds nothing'));
      expect(reason, contains('`core_lib:`'));
      expect(reason, isNot(contains('only when the application asks')));
    }
  });

  test('none is released yet', () {
    expect(
      CoreTransport.missing(abi: Abi.linuxX64, pins: null),
      contains('no released library for linux-x64'),
    );
  });
}

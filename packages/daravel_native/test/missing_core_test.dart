// What a server says that is to run on the native core and has no library of
// it: how to get one, or that there is none.
import 'dart:ffi';

import 'package:daravel/daravel.dart' show Env;
import 'package:daravel_native/src/core/transport.dart';
import 'package:daravel_native/src/hook/core_release.dart';
import 'package:test/test.dart';

void main() {
  final pins = CorePins(version: '9.9.9', sums: {'linux-x64': '0' * 64});

  test('there is a library for the platform: the build went without', () {
    final reason = CoreTransport.missing(abi: Abi.linuxX64, pins: pins);
    expect(reason, contains('`core: false`'));
    expect(reason, contains('could not fetch the library'));
    expect(reason, contains('`core: true`'));
    expect(reason, contains('`hooks: user_defines: daravel_native:`'));
    expect(reason, contains('pubspec.yaml'));
    expect(reason, contains('dart build cli'));
    expect(reason, isNot(contains('no released library')));
  });

  test('there is none for the platform: only one of your own', () {
    for (final (abi, name) in [
      (Abi.linuxArm64, 'linux-arm64'),
      (Abi.windowsX64, 'windows-x64'),
    ]) {
      final reason = CoreTransport.missing(abi: abi, pins: pins);
      expect(reason, contains('no released library'));
      expect(reason, contains('for $name'));
      expect(reason, contains('`core_lib:`'));
      expect(reason, isNot(contains('`core: true`')));
    }
  });

  test('the build has one that does not work: the reason', () {
    final reason = CoreTransport.missing(
      abi: Abi.linuxX64,
      pins: pins,
      error: 'it is of another version of daravel_native',
    );
    expect(reason, contains('does not work on this machine: it is of another'));
    expect(reason, isNot(contains('`core: true`')));
  });

  test('none is released yet', () {
    expect(
      CoreTransport.missing(abi: Abi.linuxX64, pins: null),
      allOf(contains('no released library'), contains('for linux-x64')),
    );
  });

  test('its own send timeout goes first, and without it there is none: that of '
      'the server counts', () {
    Duration? read(Map<String, String> env) =>
        CoreTransport.fromEnv(Env.fromMap(env)).sendTimeout;
    expect(read(const {'HTTP_SEND_TIMEOUT': '5'}), isNull);
    expect(read(const {'HTTP_NATIVE_SEND_TIMEOUT': ' '}), isNull);
    expect(read(const {'HTTP_NATIVE_SEND_TIMEOUT': '0'}), Duration.zero);
    expect(
      read(const {'HTTP_NATIVE_SEND_TIMEOUT': '9', 'HTTP_SEND_TIMEOUT': '5'}),
      const Duration(seconds: 9),
    );
  });
}

import 'dart:ffi';

import 'package:daravel_native/src/preflight.dart';
import 'package:test/test.dart';

/// What is checked before relic_native's library is loaded (#762, gap 8):
/// a reason means the engine serves with `dart:io` instead.
void main() {
  const x64Flags =
      'flags\t\t: fpu sse2 cx16 pni lahf_lm popcnt sse4_1 sse4_2 '
      'ssse3 aes pclmulqdq avx avx2\n';
  const arm64Features = 'Features\t: fp asimd aes pmull sha1 sha2 crc32\n';

  String? reason({
    Abi abi = Abi.linuxX64,
    String? glibc = '2.39',
    String? cpu = x64Flags,
    Set<int> windows = const {windowsAvx, windowsArmCrypto},
    Map<String, int> macos = const {macosAvx: 1, macosAes: 1},
  }) => nativeUnavailableReason(
    abi: abi,
    glibcVersion: () => glibc,
    cpuInfo: () => cpu,
    windowsFeature: windows.contains,
    macosFeature: (name) => macos[name],
  );

  test('a Linux x64 or arm64 machine with glibc 2.28 or later and the '
      'CPU flags the library needs runs it', () {
    expect(reason(), isNull);
    expect(reason(glibc: '2.28'), isNull);
    expect(reason(abi: Abi.linuxArm64, cpu: arm64Features), isNull);
  });

  test('a platform relic_native ships no library for', () {
    expect(
      reason(abi: Abi.linuxRiscv64),
      'the native engine has no library for linux_riscv64.',
    );
    expect(reason(abi: Abi.androidArm64), contains('no library'));
  });

  test('Windows: AVX on x64, the crypto extension on arm64', () {
    expect(reason(abi: Abi.windowsX64, glibc: null, cpu: ''), isNull);
    expect(reason(abi: Abi.windowsArm64, glibc: null, cpu: ''), isNull);
    expect(
      reason(abi: Abi.windowsX64, windows: const {windowsArmCrypto}),
      allOf(
        startsWith('Windows reports no AVX,'),
        contains(
          'The AVX check needs Windows 10 2004 or later; older Windows '
          'falls back to dart:io.',
        ),
      ),
    );
    expect(
      reason(abi: Abi.windowsArm64, windows: const {windowsAvx}),
      startsWith('this CPU lacks the ARMv8 crypto extension,'),
    );
  });

  test('macOS on arm64: nothing to check before loading', () {
    expect(
      reason(abi: Abi.macosArm64, glibc: null, cpu: '', macos: const {}),
      isNull,
    );
  });

  test('macOS on x64 asks sysctl for AVX and, where it exists, AES, so '
      'Rosetta 2 without AVX falls back', () {
    expect(reason(abi: Abi.macosX64), isNull);
    expect(reason(abi: Abi.macosX64, macos: const {macosAvx: 1}), isNull);
    expect(
      reason(abi: Abi.macosX64, macos: const {macosAvx: 0, macosAes: 1}),
      startsWith('this CPU lacks AVX ('),
    );
    expect(
      reason(abi: Abi.macosX64, macos: const {macosAes: 1}),
      startsWith('this CPU lacks AVX ('),
    );
    expect(
      reason(abi: Abi.macosX64, macos: const {macosAvx: 1, macosAes: 0}),
      startsWith('this CPU lacks AES ('),
    );
  });

  test('musl (no glibc) and an older glibc', () {
    expect(reason(glibc: null), contains('not glibc (musl?)'));
    expect(
      reason(glibc: '2.27'),
      'glibc 2.27 is older than 2.28, which the native engine needs.',
    );
    expect(reason(glibc: '1.99'), contains('older than 2.28'));
  });

  test('a CPU without the instructions the library is compiled for', () {
    expect(
      reason(cpu: x64Flags.replaceAll(' avx ', ' ')),
      startsWith('this CPU lacks avx,'),
    );
    expect(
      reason(cpu: x64Flags.replaceAll(' aes pclmulqdq', '')),
      startsWith('this CPU lacks aes, pclmulqdq,'),
    );
    expect(
      reason(abi: Abi.linuxArm64, cpu: 'Features\t: fp asimd\n'),
      startsWith('this CPU lacks aes, sha2,'),
    );
    // x64 reads `flags`, not arm64's `Features`.
    expect(reason(cpu: arm64Features), startsWith('this CPU lacks'));
  });

  test('no /proc/cpuinfo to read: the library is loaded', () {
    expect(reason(cpu: null), isNull);
  });

  test('this machine', () {
    // The CI runners and the machines the tests run on can load it; a
    // reason here would skip every test of the engine.
    expect(nativeUnavailableReason(), isNull);
  }, testOn: 'linux || mac-os || windows');
}

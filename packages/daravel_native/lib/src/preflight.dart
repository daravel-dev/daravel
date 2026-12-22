import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// The platforms `relic_native` ships a library for (its `NativeTarget`).
const Set<Abi> supportedAbis = {
  Abi.linuxX64,
  Abi.linuxArm64,
  Abi.macosX64,
  Abi.macosArm64,
  Abi.windowsX64,
  Abi.windowsArm64,
};

/// The oldest glibc the Linux libraries of `relic_native` load with.
const (int, int) minimumGlibc = (2, 28);

/// The CPU flags (`/proc/cpuinfo`) the x64 Linux library is compiled for:
/// `x86_64_v2+aes+pclmul+avx`, without which it stops the process with an
/// illegal instruction.
const List<String> x64CpuFlags = [
  'cx16',
  'pni',
  'lahf_lm',
  'popcnt',
  'sse4_1',
  'sse4_2',
  'ssse3',
  'aes',
  'pclmulqdq',
  'avx',
];

/// The CPU features (`/proc/cpuinfo`) the arm64 Linux library is compiled
/// for (`generic+aes+sha2`).
const List<String> arm64CpuFeatures = ['aes', 'sha2'];

/// `IsProcessorFeaturePresent`'s `PF_AVX_INSTRUCTIONS_AVAILABLE`.
const int windowsAvx = 39;

/// `IsProcessorFeaturePresent`'s `PF_ARM_V8_CRYPTO_INSTRUCTIONS_AVAILABLE`
/// (AES, PMULL, SHA1 and SHA2).
const int windowsArmCrypto = 30;

/// The `sysctl` names an x64 macOS process asks for the CPU features the
/// library is compiled for: AVX, and AES where the name exists.
const String macosAvx = 'hw.optional.avx1_0';

/// See [macosAvx].
const String macosAes = 'hw.optional.aes';

/// Why the native engine cannot run in this process, or `null` when
/// nothing seen before loading its library says so: a platform without a
/// library, a C library other than glibc 2.28 or later, or a CPU without
/// the instructions it was compiled for.
///
/// - Linux reads the CPU's flags from `/proc/cpuinfo`.
/// - Windows on x64 asks `IsProcessorFeaturePresent` for AVX, which only
///   Windows 10 2004 and later know: an older Windows answers no, and the
///   engine falls back to `dart:io` there. Windows has no feature for AES
///   or PCLMUL, so a CPU with AVX but without AES-NI (some Core i3 of the
///   Sandy Bridge and Ivy Bridge generations) passes this check and the
///   library stops the process with an illegal instruction; such a server
///   sets `DARAVEL_ENGINE=io`. Windows on arm64 asks for the crypto
///   extension.
/// - macOS on x64 asks `sysctlbyname` for `hw.optional.avx1_0` and, where
///   it exists, `hw.optional.aes`, so an x64 process under Rosetta 2
///   without AVX falls back. macOS on arm64 has them on every CPU.
///
/// The arguments stand in for this process, for tests: [macosFeature]
/// answers `null` for a name the system does not have.
String? nativeUnavailableReason({
  Abi? abi,
  String? Function()? glibcVersion,
  String? Function()? cpuInfo,
  bool Function(int feature)? windowsFeature,
  int? Function(String name)? macosFeature,
}) {
  final current = abi ?? Abi.current();
  if (!supportedAbis.contains(current)) {
    return 'the native engine has no library for $current.';
  }
  if (current == Abi.windowsX64) {
    if ((windowsFeature ?? _windowsFeature)(windowsAvx)) {
      return null;
    }
    return 'Windows reports no AVX, which the native library is '
        'compiled for (it would stop the process with an illegal '
        'instruction). The AVX check needs Windows 10 2004 or later; older '
        'Windows falls back to dart:io.';
  }
  if (current == Abi.windowsArm64) {
    if ((windowsFeature ?? _windowsFeature)(windowsArmCrypto)) {
      return null;
    }
    return 'this CPU lacks the ARMv8 crypto extension, which the '
        'native library is compiled for (it would stop the process '
        'with an illegal instruction).';
  }
  if (current == Abi.macosX64) {
    final feature = macosFeature ?? _macosFeature;
    final missing = [
      if (feature(macosAvx) != 1) 'AVX',
      if (feature(macosAes) == 0) 'AES',
    ];
    if (missing.isEmpty) {
      return null;
    }
    return 'this CPU lacks ${missing.join(' and ')} ($macosAvx, $macosAes; '
        'an x64 process under Rosetta 2 may), which the native '
        'library is compiled for (it would stop the process with an '
        'illegal instruction).';
  }
  if (current != Abi.linuxX64 && current != Abi.linuxArm64) {
    return null;
  }
  final version = (glibcVersion ?? _glibcVersion)();
  if (version == null) {
    return 'the C library is not glibc (musl?), and the native engine '
        'needs '
        'glibc ${minimumGlibc.$1}.${minimumGlibc.$2} or later.';
  }
  final parts = version.split('.');
  final major = int.tryParse(parts.first) ?? 0;
  final minor = parts.length > 1 ? int.tryParse(parts[1]) ?? 0 : 0;
  if (major < minimumGlibc.$1 ||
      (major == minimumGlibc.$1 && minor < minimumGlibc.$2)) {
    return 'glibc $version is older than '
        '${minimumGlibc.$1}.${minimumGlibc.$2}, which the native engine needs.';
  }
  final info = (cpuInfo ?? _cpuInfo)();
  if (info == null) {
    // Nothing to read: the library is loaded as it is elsewhere.
    return null;
  }
  final x64 = current == Abi.linuxX64;
  final have = _cpuFlags(info, x64 ? 'flags' : 'Features');
  final missing = [
    for (final flag in x64 ? x64CpuFlags : arm64CpuFeatures)
      if (!have.contains(flag)) flag,
  ];
  if (missing.isEmpty) {
    return null;
  }
  return 'this CPU lacks ${missing.join(', ')}, which the native '
      'library is compiled for (it would stop the process with an illegal '
      'instruction).';
}

/// The words after the first `[key] :` line of [cpuInfo]: the flags of the
/// first CPU (the kernel lists every CPU, with the same flags).
Set<String> _cpuFlags(String cpuInfo, String key) {
  for (final line in cpuInfo.split('\n')) {
    final colon = line.indexOf(':');
    if (colon < 0 || line.substring(0, colon).trim() != key) {
      continue;
    }
    return line
        .substring(colon + 1)
        .split(RegExp(r'\s+'))
        .where((word) => word.isNotEmpty)
        .toSet();
  }
  return const <String>{};
}

/// `IsProcessorFeaturePresent(feature)` of kernel32; `true` when it
/// cannot be asked, so the library is loaded as it is elsewhere.
bool _windowsFeature(int feature) {
  try {
    final function = DynamicLibrary.open('kernel32.dll')
        .lookupFunction<Int32 Function(Uint32), int Function(int)>(
          'IsProcessorFeaturePresent',
        );
    return function(feature) != 0;
  } on ArgumentError {
    return true;
  }
}

/// The integer `sysctlbyname(name)` answers on macOS, or `null` when the
/// system has no such name. When `sysctlbyname` itself cannot be found,
/// the CPU counts as having the feature, so the library is loaded as it
/// is elsewhere.
int? _macosFeature(String name) {
  final int Function(
    Pointer<Utf8>,
    Pointer<Int32>,
    Pointer<Size>,
    Pointer<Void>,
    int,
  )
  sysctlbyname;
  try {
    sysctlbyname = DynamicLibrary.process()
        .lookupFunction<
          Int32 Function(
            Pointer<Utf8>,
            Pointer<Int32>,
            Pointer<Size>,
            Pointer<Void>,
            Size,
          ),
          int Function(
            Pointer<Utf8>,
            Pointer<Int32>,
            Pointer<Size>,
            Pointer<Void>,
            int,
          )
        >('sysctlbyname');
  } on ArgumentError {
    return 1;
  }
  return using((arena) {
    final value = arena<Int32>();
    final size = arena<Size>()..value = sizeOf<Int32>();
    final result = sysctlbyname(
      name.toNativeUtf8(allocator: arena),
      value,
      size,
      nullptr,
      0,
    );
    return result == 0 ? value.value : null;
  });
}

/// This process's platform and, on Linux, its C library.
String platformText() {
  final abi = '${Abi.current()}';
  if (!Platform.isLinux) {
    return abi;
  }
  final version = _glibcVersion();
  return '$abi, ${version == null ? 'no glibc' : 'glibc $version'}';
}

String? _cpuInfo() {
  try {
    return File('/proc/cpuinfo').readAsStringSync();
  } on FileSystemException {
    return null;
  }
}

/// glibc's version (`gnu_get_libc_version`), or `null` when the process
/// has no glibc.
String? _glibcVersion() {
  try {
    final function = DynamicLibrary.process()
        .lookupFunction<Pointer<Uint8> Function(), Pointer<Uint8> Function()>(
          'gnu_get_libc_version',
        );
    final text = function();
    final units = <int>[];
    for (var i = 0; i < 32; i++) {
      final unit = text[i];
      if (unit == 0) {
        break;
      }
      units.add(unit);
    }
    return String.fromCharCodes(units);
  } on ArgumentError {
    return null;
  }
}

import 'dart:ffi';
import 'dart:io';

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

/// Why the relic engine cannot run in this process, or `null` when
/// nothing seen before loading its library says so: a platform without a
/// library, a C library other than glibc 2.28 or later, or a CPU without
/// the instructions it was compiled for (checked on Linux, from
/// `/proc/cpuinfo`). On macOS every CPU the library's minimum version runs
/// on has them; on Windows they are not checked.
///
/// The arguments stand in for this process, for tests.
String? relicUnavailableReason({
  Abi? abi,
  String? Function()? glibcVersion,
  String? Function()? cpuInfo,
}) {
  final current = abi ?? Abi.current();
  if (!supportedAbis.contains(current)) {
    return 'relic_native ships no library for $current.';
  }
  if (current != Abi.linuxX64 && current != Abi.linuxArm64) {
    return null;
  }
  final version = (glibcVersion ?? _glibcVersion)();
  if (version == null) {
    return 'the C library is not glibc (musl?), and relic_native needs '
        'glibc ${minimumGlibc.$1}.${minimumGlibc.$2} or later.';
  }
  final parts = version.split('.');
  final major = int.tryParse(parts.first) ?? 0;
  final minor = parts.length > 1 ? int.tryParse(parts[1]) ?? 0 : 0;
  if (major < minimumGlibc.$1 ||
      (major == minimumGlibc.$1 && minor < minimumGlibc.$2)) {
    return 'glibc $version is older than '
        '${minimumGlibc.$1}.${minimumGlibc.$2}, which relic_native needs.';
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
  return 'this CPU lacks ${missing.join(', ')}, which the relic_native '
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

/// The releases of the native core, as the build hook and the server know
/// them. Of its own, so that a server is not built from the hook.
library;

/// The binaries of one release of the core.
final class CorePins {
  const CorePins({required this.version, required this.sums});

  /// That of `native/Cargo.toml`; the release is `native-core-v<version>`.
  final String version;

  /// The SHA-256 of each file, by its target (`linux-x64`). A target that
  /// is not here has no released library.
  final Map<String, String> sums;

  /// The targets of a release: those whose library was loaded from Dart on
  /// a machine of their kind (`native/release/collect.sh` has the same).
  static const List<String> targets = [
    'linux-x64',
    'linux-arm64',
    'macos-arm64',
    'macos-x64',
  ];

  /// The name of the file of [target] in the release.
  static String fileName(String target) =>
      'libdaravel_native-$target.${target.startsWith('macos') ? 'dylib' : 'so'}';

  /// Where the files of the release are.
  Uri get source => Uri.parse(
    'https://github.com/daravel-dev/daravel/releases/download/'
    'native-core-v$version/',
  );
}

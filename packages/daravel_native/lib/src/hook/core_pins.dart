// Written by tool/pin_core.dart from a release of the binaries that CI
// built and attested (native/RELEASING.md). Not by hand.

import 'core_release.dart';

/// The released library this version of the package fetches.
// `null` before the first release.
// ignore: unnecessary_nullable_for_final_variable_declarations
const CorePins? corePins = CorePins(
  version: '0.2.0',
  sums: {
    'linux-x64':
        '43167c87733163a3fb751b9e6da863525a2651e452be8c3d5762eae8cbcb74e0',
    'linux-arm64':
        'e25042c62257b936a4d64a1a95e6ecc290c28deced9c2244bd67dcf02e9c5a85',
    'macos-arm64':
        'a7c622f12c113736f56cd9c6f4c764b53d74d65ca0c87265d07a30b616afc3df',
    'macos-x64':
        '5c5981db7f0563cbeca8d66927891a01e89b689f27104750999057cbd546d439',
  },
);

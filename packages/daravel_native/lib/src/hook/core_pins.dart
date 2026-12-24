// Written by tool/pin_core.dart from a release of the binaries that CI
// built and attested (native/RELEASING.md). Not by hand.

import 'core_release.dart';

/// The released library this version of the package fetches.
// `null` before the first release.
// ignore: unnecessary_nullable_for_final_variable_declarations
const CorePins? corePins = CorePins(
  version: '0.1.0',
  sums: {
    'linux-x64':
        'b3d7d46e87d0f8f4e5c5c8c8ec392db79baa1533d22e6e991846699654c62405',
    'linux-arm64':
        '42fd9d76e12cc6d4eaf738f95dc4760abb247286ea8b45c70cbcb90a5551ebfb',
    'macos-arm64':
        '5b7730d7f689392c4ee54776fe76fd56d9ee4d0cd46391517db7a19221a4f47b',
    'macos-x64':
        'c572562c2840619d2d92ab862b5be917f5683bda24cc96a0e3300d1212d6b0a2',
  },
);

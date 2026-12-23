@Tags(['integration'])
library;

import 'dart:io';
import 'dart:math';

import 'package:test/test.dart';

// The framework's suite with real processes, through Redis instead of the
// database. Not published (.pubignore): the import reaches into the
// workspace.
import '../../daravel/test/broadcasting/presence_stop_test.dart'
    show presenceStopTests;

void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  if (url == null || url.isEmpty) {
    test(
      'Presence at a stop (skipped: DARAVEL_TEST_REDIS not set)',
      () {},
      skip: true,
    );
    return;
  }
  presenceStopTests(
    fixture: 'test/fixtures/presence_server.dart',
    env: {
      'REVERB_SCALING_DRIVER': 'redis',
      'REDIS_URL': url,
      'REDIS_PREFIX': 'presence_stop_${Random().nextInt(1 << 32)}_',
    },
  );
}

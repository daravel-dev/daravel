import 'package:test/test.dart';

import '../http/stop_census_test.dart' as census;

void main() {
  for (var n = 0; n < 45; n++) {
    group('$n', census.main);
  }
}

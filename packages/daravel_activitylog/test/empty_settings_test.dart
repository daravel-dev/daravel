import 'package:daravel/daravel.dart';
import 'package:daravel_activitylog/daravel_activitylog.dart';
import 'package:test/test.dart';

void main() {
  test('an empty table name is the default one', () {
    final env = Env.fromMap({'ACTIVITY_LOGGER_TABLE_NAME': ''});
    expect(ActivityLogConfig.fromEnv(env).tableName, 'activity_log');
  });
}

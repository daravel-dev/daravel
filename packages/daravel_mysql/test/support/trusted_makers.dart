import 'dart:io';

import 'package:daravel_mysql/daravel_mysql.dart';

/// Lets everybody make a function or a trigger on the server of
/// `DARAVEL_TEST_MYSQL_ROOT`, when that is given.
///
/// MySQL writes a binary log by default, and then lets only an administrator
/// make one, or everybody after this. A test that makes one calls it itself:
/// another that ran before may have, or not.
Future<void> trustMakersOfFunctions() async {
  final root = Platform.environment['DARAVEL_TEST_MYSQL_ROOT'];
  if (root == null || root.isEmpty) {
    return;
  }
  final uri = Uri.parse(root);
  final [name, word] = uri.userInfo.split(':');
  final driver = MySqlDriver(
    host: uri.host,
    port: uri.hasPort ? uri.port : 3306,
    database: uri.path.substring(1),
    username: name,
    password: Uri.decodeComponent(word),
    allowPublicKeyRetrieval: true,
  );
  await driver.connect();
  await driver.unprepared('SET GLOBAL log_bin_trust_function_creators = 1');
  await driver.close();
}

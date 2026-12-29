// ignore_for_file: experimental_member_use

import 'package:daravel/daravel.dart';
import 'package:daravel_native/native_core.dart';

/// Serves on a port that others may share, says which, and goes on until it
/// is killed.
Future<void> main() async {
  final server = await CoreTransport().bind(
    const ServeOptions(host: '127.0.0.1', port: 0, shared: true),
    (exchange) => exchange.abort(),
  );
  print(server.port);
}

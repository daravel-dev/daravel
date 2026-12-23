import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';

import '../../../daravel/test/broadcasting/fixtures/presence_server.dart'
    show presenceApp;

/// The framework's broadcasting server with Redis, for
/// presence_stop_test.dart.
Future<void> main() => Application.serveWith(createApp);

Application createApp() => presenceApp().withRedis().create();

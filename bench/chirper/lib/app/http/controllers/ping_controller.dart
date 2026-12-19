import 'package:daravel/daravel.dart';

final class PingController {
  /// `GET /api/ping`
  Object? ping(Request request) => <String, Object?>{
    'message': 'pong',
    'time': now().toUtc().toIso8601String(),
  };
}

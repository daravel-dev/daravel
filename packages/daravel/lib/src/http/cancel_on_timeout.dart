import '../foundation/exceptions.dart';
import '../foundation/env.dart';

/// What happens to the work of a request that ran past its timeout
/// (`HTTP_CANCEL_ON_TIMEOUT`). The client gets its 503 either way.
enum CancelOnTimeout {
  /// The work runs on to its end; a log line and
  /// `http_request_timeouts_total` say what it waited on.
  observe;

  /// Reads `HTTP_CANCEL_ON_TIMEOUT`: unset or empty is [observe], and a
  /// value it does not know is a [ConfigException]. So is `enforce`, which
  /// this version cannot do yet: an application that asks for it must not
  /// run on in the belief that it has it.
  static CancelOnTimeout fromEnv(Env env) {
    final raw = env.maybeString('HTTP_CANCEL_ON_TIMEOUT')?.trim() ?? '';
    return switch (raw.toLowerCase()) {
      '' || 'observe' => observe,
      'enforce' => throw const ConfigException(
        'HTTP_CANCEL_ON_TIMEOUT=enforce is not available in this version of '
        'Daravel: use observe, or leave it unset.',
      ),
      _ => throw ConfigException(
        'HTTP_CANCEL_ON_TIMEOUT "$raw" is not a mode: use observe.',
      ),
    };
  }
}

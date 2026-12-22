import '../foundation/cancellation.dart';
import '../foundation/env.dart';
import '../foundation/exceptions.dart';

/// What happens to the work of a request that ran past its timeout
/// (`HTTP_CANCEL_ON_TIMEOUT`). The client gets its 503 either way.
enum CancelOnTimeout {
  /// The work runs on to its end; a log line and
  /// `http_request_timeouts_total` say what it waited on.
  observe,

  /// The work is cancelled too: the [CancellationToken] its handler runs
  /// under is, so an open transaction rolls back and the next query throws
  /// [OperationCancelledException].
  enforce;

  /// Reads `HTTP_CANCEL_ON_TIMEOUT`: unset or empty is [observe], and a
  /// value it does not know is a [ConfigException].
  static CancelOnTimeout fromEnv(Env env) {
    final raw = env.maybeString('HTTP_CANCEL_ON_TIMEOUT')?.trim() ?? '';
    return switch (raw.toLowerCase()) {
      '' || 'observe' => observe,
      'enforce' => enforce,
      _ => throw ConfigException(
        'HTTP_CANCEL_ON_TIMEOUT "$raw" is not a mode: use observe or '
        'enforce.',
      ),
    };
  }
}

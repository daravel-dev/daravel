import 'dart:io';

/// For each connection to [port] of this host, after what time Linux asks the
/// other side for a sign of life, or null where it does not
/// (`/proc/net/tcp`, whose timer `02` that is).
List<Duration?> keepAliveTimers(int port) {
  final server = ':${port.toRadixString(16).padLeft(4, '0').toUpperCase()}';
  return [
    for (final line in File('/proc/net/tcp').readAsLinesSync().skip(1))
      if (line.trim().split(RegExp(' +'))
          case [
            _,
            _,
            final remote,
            '01', // Established.
            _,
            final timer,
            ...,
          ]
          when remote.endsWith(server))
        timer.startsWith('02:')
            ? Duration(
                milliseconds: 10 * int.parse(timer.substring(3), radix: 16),
              )
            : null,
  ];
}

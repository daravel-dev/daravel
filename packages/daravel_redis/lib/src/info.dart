import 'dart:convert';

/// The fields of an `INFO` reply.
Map<String, String> parseRedisInfo(Object? info) => {
  for (final line in LineSplitter.split('${info ?? ''}'))
    if (line.indexOf(':') case final int colon
        when colon > 0 && !line.startsWith('#'))
      line.substring(0, colon): line.substring(colon + 1).trim(),
};

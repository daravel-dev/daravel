import 'dart:math';

import '../http/headers.dart';

/// The W3C Trace Context a request arrived with: `traceparent` per
/// [Trace Context Level 1](https://www.w3.org/TR/trace-context-1/), read
/// strictly (anything the specification says to ignore is ignored), and
/// `tracestate`, whose keys follow
/// [Level 2](https://www.w3.org/TR/trace-context-2/), a superset of Level
/// 1's.
///
/// `Request.traceContext` holds it; the kernel puts [traceId], [spanId] and
/// [parentId] in the log context as `trace_id`, `span_id` and
/// `parent_span_id`, the names OpenTelemetry gives them. [traceState] is
/// never logged.
///
/// It is read from any caller, as the specification asks of a service
/// that takes part in a trace: the identifiers say which trace a request
/// belongs to and grant nothing, and only lowercase hex reaches a log
/// line. A caller can still claim to belong to any trace, so a trace id
/// is a correlation hint, never proof of where a request came from.
final class TraceContext {
  TraceContext._({
    required this.traceId,
    required this.parentId,
    required this.traceFlags,
    required this.traceState,
  }) : spanId = _newSpanId();

  /// The trace this request belongs to: 32 lowercase hex characters, not
  /// all zero.
  final String traceId;

  /// The caller's span, the `parent-id` of `traceparent`: 16 lowercase hex
  /// characters, not all zero. Logged as `parent_span_id`.
  final String parentId;

  /// The span of this server's handling of the request, new for every
  /// request: 16 lowercase hex characters from a secure random source, not
  /// all zero. Logged as `span_id`; the `parent-id` of a call this request
  /// makes in the same trace.
  final String spanId;

  /// The `trace-flags` the caller sent, reduced to the one flag version
  /// `00` defines, sampled (`0x01`): `0` or `1`. The other bits are not
  /// kept, so they are never passed on (Level 1, §3.2.2.5.2).
  final int traceFlags;

  /// The `sampled` flag: the caller may have recorded its span.
  bool get sampled => traceFlags & 0x01 != 0;

  /// The `tracestate` list, an opaque value for the tracing vendors that
  /// wrote it: its members in order, without the whitespace around them
  /// and without empty ones, joined by `,`. `null` when none came, or when
  /// Daravel does not accept what came ([isValidTraceState]): a list over
  /// 512 characters is dropped whole, not truncated.
  final String? traceState;

  /// The context in [headers]: one `traceparent` header ([parse]), and the
  /// `tracestate` headers combined in order, as RFC 9110 combines a list
  /// sent in several header fields. `null` without `traceparent`, or with
  /// more than one.
  static TraceContext? fromHeaders(Headers headers) {
    final parents = headers.all('traceparent');
    if (parents.length != 1) {
      return null;
    }
    final states = headers.all('tracestate');
    return parse(
      parents.single,
      tracestate: states.isEmpty ? null : states.join(','),
    );
  }

  /// Parses a `traceparent` value; `null` when it is not valid, and then
  /// [tracestate] is not read either.
  ///
  /// Version `00` is `00-<trace-id>-<parent-id>-<trace-flags>`, exactly 55
  /// characters: a 32-character trace id and a 16-character parent id that
  /// are not all zero, and two flag characters, all lowercase hex. A later
  /// version (any two lowercase hex digits but `ff`) is read the same way
  /// over its first 55 characters, which must be followed by nothing or a
  /// `-`; what follows is ignored. Spaces and tabs around the value are
  /// allowed.
  ///
  /// An invalid [tracestate] leaves the trace parent: [traceState] is
  /// `null`.
  static TraceContext? parse(String traceparent, {String? tracestate}) {
    final value = _trimOws(traceparent);
    if (value.length < 55) {
      return null;
    }
    final version = value.substring(0, 2);
    if (!_isLowerHex(version) || version == 'ff') {
      return null;
    }
    if (version == '00') {
      if (value.length != 55) {
        return null;
      }
    } else if (value.length > 55 && value.codeUnitAt(55) != _dash) {
      return null;
    }
    if (value.codeUnitAt(2) != _dash ||
        value.codeUnitAt(35) != _dash ||
        value.codeUnitAt(52) != _dash) {
      return null;
    }
    final traceId = value.substring(3, 35);
    final parentId = value.substring(36, 52);
    final flags = value.substring(53, 55);
    if (!_isLowerHex(traceId) ||
        _isZero(traceId) ||
        !_isLowerHex(parentId) ||
        _isZero(parentId) ||
        !_isLowerHex(flags)) {
      return null;
    }
    final traceFlags = int.parse(flags, radix: 16);
    return TraceContext._(
      traceId: traceId,
      parentId: parentId,
      traceFlags: traceFlags & 0x01,
      traceState: tracestate == null ? null : _normalizedState(tracestate),
    );
  }

  /// Whether Daravel accepts [value] as a `tracestate`: at most 32 list
  /// members separated by `,`, each `key=value` with optional spaces and
  /// tabs around it. A key, as Level 2 has it, is a lowercase letter or a
  /// digit and up to 255 more of `a-z0-9_-*/@` (every Level 1 key is one).
  /// A value is 1 to 256 printable ASCII characters but `,` and `=`,
  /// without a trailing space. Empty members are allowed and not counted;
  /// a key given twice is kept as it is.
  ///
  /// And at most 512 characters, the length the specification asks every
  /// vendor to propagate: that is Daravel's limit, not a rule of the
  /// specification, which lets a vendor drop members to fit. A longer
  /// list is dropped whole, not truncated.
  static bool isValidTraceState(String value) =>
      value.length <= 512 && _members(value) != null;

  /// The members of [value] without the whitespace around them and without
  /// the empty ones, or `null` when [value] is not a valid list (apart
  /// from its length).
  static List<String>? _members(String value) {
    final members = <String>[];
    for (final raw in value.split(',')) {
      final member = _trimOws(raw);
      if (member.isEmpty) {
        continue;
      }
      final equals = member.indexOf('=');
      if (equals == -1 ||
          !_key.hasMatch(member.substring(0, equals)) ||
          !_value.hasMatch(member.substring(equals + 1))) {
        return null;
      }
      members.add(member);
      if (members.length > 32) {
        return null;
      }
    }
    return members;
  }

  static String? _normalizedState(String value) {
    if (value.length > 512) {
      return null;
    }
    final members = _members(value);
    return members == null || members.isEmpty ? null : members.join(',');
  }

  static final RegExp _key = RegExp(r'^[a-z0-9][a-z0-9_\-*/@]{0,255}$');

  static final RegExp _value = RegExp(
    r'^[\x20-\x2b\x2d-\x3c\x3e-\x7e]{0,255}[\x21-\x2b\x2d-\x3c\x3e-\x7e]$',
  );

  static const int _dash = 0x2d;

  static bool _isLowerHex(String value) {
    for (final unit in value.codeUnits) {
      if (!(unit >= 0x30 && unit <= 0x39 || unit >= 0x61 && unit <= 0x66)) {
        return false;
      }
    }
    return true;
  }

  static bool _isZero(String value) {
    for (final unit in value.codeUnits) {
      if (unit != 0x30) {
        return false;
      }
    }
    return true;
  }

  /// [value] without spaces and tabs (RFC 9110's OWS) at either end.
  static String _trimOws(String value) {
    var start = 0;
    var end = value.length;
    while (start < end && _isOws(value.codeUnitAt(start))) {
      start++;
    }
    while (end > start && _isOws(value.codeUnitAt(end - 1))) {
      end--;
    }
    return value.substring(start, end);
  }

  static bool _isOws(int unit) => unit == 0x20 || unit == 0x09;

  static final Random _random = Random.secure();

  static String _newSpanId() {
    while (true) {
      final high = _random.nextInt(1 << 32);
      final low = _random.nextInt(1 << 32);
      if (high != 0 || low != 0) {
        return high.toRadixString(16).padLeft(8, '0') +
            low.toRadixString(16).padLeft(8, '0');
      }
    }
  }
}

import 'dart:async';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

import 'crypto.dart';

/// Writes [data] as one complete Zstandard frame (RFC 8878), for the
/// `zstdEncoder` of `withTeobiefy` and `withTeobiefyProfiles`: libzstd
/// through FFI, for example, in place of the built-in writer,
/// [TeobiefyCrypto.zstdFrame] (compressed in pure Dart) or, with
/// `TEOBIEFY_ZSTD=stored`, [TeobiefyCrypto.zstdStoredFrame]. An encoder
/// given there is used whatever `TEOBIEFY_ZSTD` says.
///
/// [data] is what would otherwise be framed by [TeobiefyCrypto.zstdFrame]:
/// on the `teobiefy` middleware the JSON of the response's `data`; on a
/// `compressed` profile the JSON of `data`, or, with `replayProtection` and
/// a `compressed_signed` or `compressed_encrypted` profile, the replay
/// envelope `{"ts":…,"rnonce":…,"payload":…}` that wraps it.
///
/// The contract:
///
/// - Return one complete frame that any zstd decoder reads
///   (`zstd_uncompress`, a mobile library, the browser's): without a
///   dictionary, and with nothing before or after it. Its bytes are used
///   as they are: sealed, signed or base64-encoded, with nothing added.
///   Only the first four bytes are checked, against the frame's magic
///   number `28 B5 2F FD`; nothing else is decoded.
/// - [data] is an unmodifiable view: writing into it throws, and that
///   counts as a failure (below), so the fallback frames the bytes intact.
/// - It may return a [Future], to compress a large body on another isolate
///   (`Isolate.run`) instead of holding up the server's other requests.
///   The future must complete: the response waits for it, and Daravel puts
///   no timeout on it, so an encoder that offloads its work should put its
///   own timeout on that work.
///
/// An encoder that throws, whose future fails, or whose output does not
/// start with the magic number (raw JSON, an empty list) does not fail the
/// response: that response is framed by the built-in writer instead,
/// [TeobiefyCrypto.zstdFrame], or [TeobiefyCrypto.zstdStoredFrame] with
/// `TEOBIEFY_ZSTD=stored`.
/// A warning is logged the first time it happens on each of the two paths
/// of an application (the `teobiefy` middleware and the profiles), and in
/// each worker isolate, which holds its own. It names only the type of the
/// exception, not its message, which could quote the payload. The encoder
/// is still asked for the next response.
typedef TeobiefyZstdEncoder = FutureOr<Uint8List> Function(Uint8List data);

/// The owners of an encoder that failed (a `TeobiefyService` or
/// `TeobiefyProfiles`, one each per path of an application): warned once
/// each.
final Expando<bool> _warned = Expando('teobiefy zstd encoder warned');

/// The built-in writer: [TeobiefyCrypto.zstdStoredFrame] when [stored]
/// (`TEOBIEFY_ZSTD=stored`), else [TeobiefyCrypto.zstdFrame].
Uint8List Function(List<int> data) teobiefyBuiltInFrame({
  required bool stored,
}) => stored ? TeobiefyCrypto.zstdStoredFrame : TeobiefyCrypto.zstdFrame;

/// [data] framed by [encoder], or by [fallback] (the built-in writer the
/// configuration chooses) when [encoder] fails or its output does not
/// start with the zstd magic number; the first such failure for [owner] is
/// logged as a warning.
Future<Uint8List> teobiefyZstdEncode(
  Object owner,
  TeobiefyZstdEncoder encoder,
  Uint8List data, {
  Uint8List Function(List<int> data) fallback = TeobiefyCrypto.zstdFrame,
}) async {
  String problem;
  try {
    final frame = await encoder(data.asUnmodifiableView());
    if (_hasMagic(frame)) {
      return frame;
    }
    problem =
        'returned ${frame.length} byte(s) that are not a zstd frame (no '
        'magic number 28 B5 2F FD)';
  } on Object catch (error) {
    // The type only: the message of an encoder's exception could quote
    // the payload it was given.
    problem = 'failed (${error.runtimeType})';
  }
  if (_warned[owner] != true) {
    _warned[owner] = true;
    // Without an active container (TeobiefyProfiles used on its own) there
    // is no log to write to, and the answer must still go out.
    Container.currentOrNull?.tryMake<Logger>()?.warning(
      'Teobiefy: the zstd encoder $problem; responses it fails on are '
      'framed by the built-in writer (TeobiefyCrypto.zstdFrame, or '
      'zstdStoredFrame with TEOBIEFY_ZSTD=stored) instead. Logged once.',
    );
  }
  return fallback(data);
}

/// Whether [frame] starts with the Zstandard frame magic number
/// (0xFD2FB528, little-endian); nothing past it is read.
bool _hasMagic(Uint8List frame) =>
    frame.length >= 4 &&
    frame[0] == 0x28 &&
    frame[1] == 0xB5 &&
    frame[2] == 0x2F &&
    frame[3] == 0xFD;

part of 'response.dart';

/// The bytes of a JSON array of [items], written as the items arrive:
/// each item is encoded with the same writer as [Response.json] as soon
/// as it is produced, so a response never holds every row at once.
/// With [wrap], the array is the value of that key in
/// an object: `{"data":[...]}`, as Laravel's `response()->streamJson()`
/// writes.
///
/// Bytes go out in chunks of about [flushBytes] (64 KiB), a balance between
/// socket writes and memory; the last chunk may be smaller. The result is
/// byte for byte what [Response.json] writes for the collected list.
Stream<List<int>> jsonArrayBytes(
  Stream<Object?> items, {
  bool phpCompatible = false,
  String? wrap,
  int flushBytes = 64 * 1024,
}) => phpCompatible
    ? _phpArrayBytes(items, wrap, flushBytes)
    : _utf8ArrayBytes(items, wrap, flushBytes);

Stream<List<int>> _utf8ArrayBytes(
  Stream<Object?> items,
  String? wrap,
  int flushBytes,
) async* {
  // Finish one value at a time so the writer is free while the stream
  // waits, and an encoding error's partial result contains only that value.
  final buffer = BytesBuilder();
  if (wrap != null) {
    buffer
      ..addByte(0x7B) // {
      ..add(encodeJsonUtf8(wrap, Response._toEncodable, dates: true))
      ..addByte(0x3A); // :
  }
  buffer.addByte(0x5B); // [
  var first = true;
  await for (final item in items) {
    if (!first) {
      buffer.addByte(0x2C); // ,
    }
    first = false;
    buffer.add(encodeJsonUtf8(item, Response._toEncodable, dates: true));
    if (buffer.length >= flushBytes) {
      yield buffer.takeBytes();
    }
  }
  buffer.addByte(0x5D); // ]
  if (wrap != null) {
    buffer.addByte(0x7D); // }
  }
  yield buffer.takeBytes();
}

Stream<List<int>> _phpArrayBytes(
  Stream<Object?> items,
  String? wrap,
  int flushBytes,
) async* {
  final encode = Response.encodePhpJson;
  final buffer = StringBuffer();
  if (wrap != null) {
    buffer
      ..write('{')
      ..write(encode(wrap))
      ..write(':');
  }
  buffer.write('[');
  var first = true;
  await for (final item in items) {
    if (!first) {
      buffer.write(',');
    }
    first = false;
    buffer.write(encode(item));
    if (buffer.length >= flushBytes) {
      yield utf8.encode(buffer.toString());
      buffer.clear();
    }
  }
  buffer.write(']');
  if (wrap != null) {
    buffer.write('}');
  }
  yield utf8.encode(buffer.toString());
}

import 'dart:convert';
import 'dart:typed_data';

import 'package:daravel/daravel.dart' show formatDateTime;

/// Prepared-statement parameters in the form MySQL stores what Laravel
/// writes, or null for none.
///
/// Only a `Uint8List` is bytes, for BINARY, VARBINARY and BLOB columns
/// (#522). Every other list, a `List<int>` included, and every map is JSON
/// text, for JSON columns: a list keeps its list meaning on every driver.
List<Object?>? mysqlBindings(List<Object?> bindings) {
  if (bindings.isEmpty) {
    return null;
  }
  final values = List<Object?>.filled(bindings.length, null);
  for (var i = 0; i < values.length; i++) {
    final value = bindings[i];
    values[i] = switch (value) {
      // Nearly all: asked first, before the six kinds that are not.
      null || String() || num() => value,
      bool() => value ? 1 : 0,
      DateTime() => formatDateTime(value),
      Enum() => value.name,
      Uint8List() => value,
      Map<Object?, Object?>() || List<Object?>() => jsonEncode(value),
      _ => value,
    };
  }
  return values;
}

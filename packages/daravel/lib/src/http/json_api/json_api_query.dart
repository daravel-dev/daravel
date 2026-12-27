import 'dart:collection';

import '../../foundation/secret_hash.dart';
import '../request.dart';
import 'json_api_request.dart';

/// What the query of a request asks of the JSON:API resources in its answer,
/// put in order once for all of them: each looks for its own few names,
/// however many the client wrote.
final class JsonApiQuery {
  JsonApiQuery._(this._query);

  /// What [request] asks for: nothing without one.
  factory JsonApiQuery.of(Request? request) => request == null
      ? _none
      : _cache[request] ??= JsonApiQuery._(JsonApiRequest.of(request));

  static final Expando<JsonApiQuery> _cache = Expando<JsonApiQuery>();
  static final JsonApiQuery _none = JsonApiQuery._(JsonApiRequest.of(null));

  final JsonApiRequest _query;
  final Map<String, Set<String>?> _fields = {};

  /// The request whose query it is.
  Request? get request => _query.request;

  /// The attributes that `?fields[type]=` names, or null when it does not
  /// name the [type].
  Set<String>? fieldsOf(String type) => _fields.putIfAbsent(
    type,
    () => _query.hasSparseFieldset(type)
        ? (HashSet<String>(hashCode: secretHash)
            ..addAll(_query.sparseFields(type)))
        : null,
  );

  /// The relations that `?include=` names.
  late final IncludedRelations included = () {
    final included = IncludedRelations._();
    for (final relation in _query.sparseIncluded()) {
      final below = included._add(relation);
      for (final path in _query.sparseIncluded(relation)) {
        path.split('.').fold(below, (above, name) => above._add(name));
      }
    }
    return included;
  }();
}

/// The relations asked for, and those asked for below each.
final class IncludedRelations {
  IncludedRelations._();

  /// No relation.
  static final IncludedRelations none = IncludedRelations._();

  final Map<String, IncludedRelations> _below = LinkedHashMap(
    hashCode: secretHash,
  );

  /// The relations, in the order they were first named.
  Iterable<String> get names => _below.keys;

  /// Whether no relation is asked for.
  bool get isEmpty => _below.isEmpty;

  /// Those asked for below the relation [name], or null when that is not
  /// asked for.
  IncludedRelations? operator [](String name) => _below[name];

  IncludedRelations _add(String name) =>
      _below.putIfAbsent(name, IncludedRelations._);
}

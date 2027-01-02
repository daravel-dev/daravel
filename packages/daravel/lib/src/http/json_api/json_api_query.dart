import 'dart:collection';

import '../../database/orm/model.dart';
import '../../foundation/secret_hash.dart';
import '../request.dart';
import 'json_api_request.dart';
import 'json_api_resource.dart';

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
  final Map<String, Set<String>> _fields = {};

  /// This, for a resource, which may outlive the request and must not keep it.
  late final WeakReference<JsonApiQuery> weak = WeakReference(this);

  /// What the relationships of a resource gave below which something was
  /// loaded, by name, until the resource is written: a resolver may make its
  /// models anew each time it is asked. Here and not on the resource, which
  /// may outlive the request.
  final Map<Object, Map<String, Object?>> given = Map.identity();

  /// The relationships a resource declared once its relations were loaded,
  /// until it is written.
  final Map<Object, Map<String, JsonApiRelationship<Model>>> declared =
      Map.identity();

  /// The request whose query it is.
  Request? get request => _query.request;

  /// The attributes that `?fields[type]=` names, or null when it does not
  /// name the [type].
  Set<String>? fieldsOf(String type) {
    if (!_query.hasSparseFieldset(type)) {
      return null;
    }
    return _fields[type] ??= (HashSet(hashCode: secretHash)
      ..addAll(_query.sparseFields(type)));
  }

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

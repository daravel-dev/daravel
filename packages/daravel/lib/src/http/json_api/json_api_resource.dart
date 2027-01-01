import 'dart:math';

import '../../database/orm/model.dart';
import '../../database/orm/model_collection.dart';
import '../../database/orm/relations.dart';
import '../merged_members.dart';
import '../request.dart';
import '../resources.dart';
import '../response.dart';
import 'json_api_query.dart';

const String _mediaType = 'application/vnd.api+json';

/// A relation a [JsonApiResource] can expose. There is no `toResource` without
/// reflection, so it names the resource for its models.
final class JsonApiRelationship<R extends Model> {
  /// A relationship whose models the given function turns into resources;
  /// [resolver] replaces the loaded relation, with models, or with a
  /// [JsonApiResource] or [JsonApiCollection] that is used as it is.
  JsonApiRelationship(this._wrap, {this.resolver});

  final JsonApiResource<R> Function(R model) _wrap;

  /// Replaces the loaded relation.
  final Object? Function(Model parent)? resolver;

  /// The resource of [model].
  JsonApiResource<Object?> wrap(Model model) => _wrap(model as R);

  /// Whether a [resolver] gives the related models.
  bool get isCustom => resolver != null;

  /// The related models of [parent] from the [resolver].
  Object? resolve(Model parent) => resolver!(parent);

  /// The resources of what [resolver], or the loaded relation [name], gives
  /// for [parent]: a list, one or null.
  Object? _relatedOf(Model parent, String name) =>
      switch (isCustom ? resolve(parent) : parent.relations[name]) {
        final JsonApiCollection<Object?> given => given._resources,
        final Iterable<Object?> many => [
          for (final child in many) ?_resourceOf(child),
        ],
        final related => _resourceOf(related),
      };

  /// The resource of [related], or null when that is neither a model nor a
  /// resource.
  JsonApiResource<Object?>? _resourceOf(Object? related) => switch (related) {
    final JsonApiResource<Object?> given => given,
    final Model model => wrap(model),
    _ => null,
  };
}

/// An entry of `included`, before duplicates go.
final class _Include {
  _Include(this.resource, this.type, this.id, {required this.unique});

  final JsonApiResource<Object?> resource;
  final String type;
  final String id;

  /// False for `BelongsToMany`: the same row with other content (its pivot
  /// data) is another entry.
  final bool unique;
}

/// Laravel 13's `JsonApiResource`: a [JsonResource] in the JSON:API v1.1 shape.
///
/// ```dart
/// final class PostResource extends JsonApiResource<Post> {
///   PostResource(super.resource);
///
///   @override
///   String toType(Request? request) => 'posts';
///
///   @override
///   Map<String, Object?> toArray(Request? request) => {
///     'title': resource.title,
///   };
///
///   @override
///   Map<String, JsonApiRelationship<Model>> toRelationships(Request? request) =>
///       {'author': JsonApiRelationship<User>(UserResource.new)};
/// }
/// ```
///
/// `?fields[posts]=title` narrows the attributes. A relationship shows when
/// `?include=author` asks for it. Returned from a route, the kernel loads what
/// the query asks for first; anywhere else, what is not loaded is left out.
abstract class JsonApiResource<T> extends JsonResource<T>
    implements PreparedResponsable {
  /// A JSON:API resource for [resource].
  JsonApiResource(super.resource);

  /// The top-level `jsonapi` member, from [configure].
  static Map<String, Object?> jsonApiInformation = const {};

  static int _depth = 5;

  /// How deep `?include=` reaches, and a resolver whose resources lead on.
  static int get relationshipDepth => _depth;

  /// Limits how deep `?include=` reaches, and a resolver whose resources lead
  /// on (5 by default).
  static void maxRelationshipDepth(int depth) {
    _depth = depth < 0 ? 0 : depth;
  }

  /// Sets the `jsonapi` member of every response.
  static void configure({
    String? version,
    List<String> ext = const [],
    List<String> profile = const [],
    Map<String, Object?> meta = const {},
  }) {
    jsonApiInformation = {
      'version': ?version,
      if (ext.isNotEmpty) 'ext': ext,
      if (profile.isNotEmpty) 'profile': profile,
      if (meta.isNotEmpty) 'meta': meta,
    };
  }

  /// The `type` member. No default: naming it after the class needs mirrors.
  String toType(Request? request);

  /// The `id` member; a model's key by default.
  String? toId(Request? request) => null;

  /// The `attributes` member; [toArray] by default.
  Map<String, Object?> toAttributes(Request? request) => toArray(request);

  @override
  Map<String, Object?> toArray(Request? request) => const {};

  /// The relationships the resource exposes, by name.
  Map<String, JsonApiRelationship<Model>> toRelationships(Request? request) =>
      const {};

  /// The `links` member of the resource object.
  Map<String, Object?> toLinks(Request? request) => const {};

  /// The `meta` member of the resource object.
  Map<String, Object?> toMeta(Request? request) => const {};

  /// Relations a parent asked for through `a.b`; null reads the query.
  IncludedRelations? _requested;

  /// Set on included resources: what is loaded shows as well.
  bool _includesLoaded = false;

  /// How many relationships lead to it from the resource that was returned, the
  /// shortest way, in the answer to [_levelFor].
  int _level = 0;
  WeakReference<JsonApiQuery>? _levelFor;

  /// [_level] in the answer to [query]: 0 for the one that is returned. One
  /// that is kept over requests begins anew.
  int _levelIn(JsonApiQuery query) =>
      identical(_levelFor?.target, query) ? _level : 0;

  List<_Include>? _includes;

  /// The query [_includes] is for: another one asks for other relations. It
  /// knows its request, which a resource that is kept must not keep with it.
  WeakReference<JsonApiQuery>? _compiledFor;
  Map<String, Object?> _identifiers = const {};

  String _id(Request? request) {
    final id = toId(request);
    if (id != null) {
      return id;
    }
    final model = resource;
    if (model is Model) {
      return '${model.key}';
    }
    throw StateError('$runtimeType needs a toId: its resource is no model.');
  }

  IncludedRelations _requestedOf(JsonApiQuery query) =>
      _requested ?? (_includesLoaded ? .none : query.included);

  void _compile(JsonApiQuery query) {
    if (_includes != null && identical(_compiledFor?.target, query)) {
      return;
    }
    _compiledFor = WeakReference(query);
    _identifiers = const {};
    final includes = _includes = <_Include>[];
    final model = resource;
    if (model is! Model) {
      return;
    }
    final given = query.given.remove(this) ?? const {};
    final declared =
        query.declared.remove(this) ?? toRelationships(query.request);
    final identifiers = <String, Object?>{};
    final requested = _requestedOf(query);
    final level = _levelIn(query) + 1;
    for (final MapEntry(key: name, value: relationship) in declared.entries) {
      // What is loaded has an end. A resolver may make its models anew, each
      // with the next: it is followed as deep as a request can ask.
      final nested =
          requested[name] ??
          (_includesLoaded &&
                  model.relationLoaded(name) &&
                  (!relationship.isCustom || level <= _depth)
              ? .none
              : null);
      if (nested == null) {
        continue;
      }
      if (!relationship.isCustom && !model.relationLoaded(name)) {
        continue;
      }
      Map<String, Object?> identify(
        JsonApiResource<Object?> included, {
        required bool unique,
      }) {
        final known = included._levelIn(query);
        included
          .._requested = nested
          .._level = known == 0 ? level : min(known, level)
          .._levelFor = query.weak;
        if (!nested.isEmpty) {
          included
            .._includesLoaded = true
            .._compile(query);
        }
        final type = included.toType(query.request);
        final id = included._id(query.request);
        includes.add(_Include(included, type, id, unique: unique));
        return {'id': id, 'type': type};
      }

      final related = given.containsKey(name)
          ? given[name]
          : relationship._relatedOf(model, name);
      if (related is List<JsonApiResource<Object?>>) {
        final unique =
            model.modelDefinition.relation(name) is! BelongsToMany<Model>;
        identifiers[name] = {
          'data': [
            for (final resource in related) identify(resource, unique: unique),
          ],
        };
      } else {
        identifiers[name] = {
          'data': related is JsonApiResource<Object?>
              ? identify(related, unique: true)
              : null,
        };
      }
    }
    _identifiers = identifiers;
  }

  /// The resource object.
  @override
  Map<String, Object?> resolve([Request? request]) {
    final query = JsonApiQuery.of(request);
    final type = toType(request);
    var attributes = filtered(toAttributes(request), request);
    if (query.fieldsOf(type) case final fields?) {
      attributes = {
        for (final entry in attributes.entries)
          if (fields.contains(entry.key)) entry.key: entry.value,
      };
    }
    _compile(query);
    final links = toLinks(request);
    final meta = toMeta(request);
    return {
      'id': _id(request),
      'type': type,
      if (attributes.isNotEmpty) 'attributes': attributes,
      if (_identifiers.isNotEmpty) 'relationships': _identifiers,
      if (links.isNotEmpty) 'links': links,
      if (meta.isNotEmpty) 'meta': meta,
    };
  }

  /// Breadth first, each object once per type: `chaperone`d relations loop.
  List<(_Include, Map<String, Object?>)> _resolveIncludes(JsonApiQuery query) {
    if (resource is! Model) {
      return const [];
    }
    _compile(query);
    final results = <(_Include, Map<String, Object?>)>[];
    final queue = [..._includes!];
    final visited = Map<Object?, Set<String>>.identity()
      ..[resource] = {toType(query.request)};
    for (var index = 0; index < queue.length; index++) {
      final include = queue[index];
      final seen = visited.putIfAbsent(
        include.resource.resource,
        () => <String>{},
      );
      if (!seen.add(include.type)) {
        continue;
      }
      final object = (include.resource.._includesLoaded = true).resolve(
        query.request,
      );
      queue.addAll(include.resource._includes ?? const []);
      results.add((
        include,
        {
          'id': include.id,
          'type': include.type,
          for (final member in const [
            'attributes',
            'relationships',
            'links',
            'meta',
          ])
            if (object[member] != null) member: object[member],
        },
      ));
    }
    return results;
  }

  /// Each object once, as `uniqueStrict('_uniqueKey')`: by its id and type,
  /// and one of a `BelongsToMany` by its content too, also beside one that
  /// another relation names. It is written out only when there is another to
  /// compare it with.
  static List<Map<String, Object?>> _unique(
    Iterable<(_Include, Map<String, Object?>)> included,
  ) {
    final seen = <(String, String)>{};
    final first = <(String, String), Map<String, Object?>>{};
    final contents = <(String, String), Set<String>>{};
    bool isNew(_Include include, Map<String, Object?> object) {
      final key = (include.id, include.type);
      if (include.unique && !seen.add(key)) {
        return false;
      }
      final other = first[key];
      if (other == null) {
        first[key] = object;
        return true;
      }
      return (contents[key] ??= {
        Response.encodeJson(other),
      }).add(Response.encodeJson(object));
    }

    return [
      for (final (include, object) in included)
        if (isNew(include, object)) object,
    ];
  }

  @override
  Future<void> prepare(Request request) => _loadRequested([this], request);

  /// Loads what the query asks for, a level at a time, for a whole page.
  static Future<void> _loadRequested(
    List<JsonApiResource<Object?>> resources,
    Request request,
  ) async {
    if (resources.isEmpty) {
      return;
    }
    final query = JsonApiQuery.of(request);
    await _loadMissing(query, resources, resources.first._requestedOf(query));
  }

  static Future<void> _loadMissing(
    JsonApiQuery query,
    List<JsonApiResource<Object?>> resources,
    IncludedRelations requested,
  ) async {
    final parents = [
      for (final resource in resources)
        if (resource.resource case final Model model)
          // Compiled before the load below, it would miss what that brings.
          (resource.._includes = null, model),
    ];
    if (parents.isEmpty || requested.isEmpty) {
      return;
    }
    final definition = parents.first.$2.modelDefinition;
    bool known(String name) => definition.relation(name) != null;
    final declared = [
      for (final (resource, model) in parents)
        (resource.toRelationships(query.request), model),
    ];
    for (final name in requested.names.where(known)) {
      final missing = [
        for (final (relationships, model) in declared)
          if (relationships.containsKey(name) && !model.relationLoaded(name))
            model,
      ];
      if (missing.isEmpty) {
        continue;
      }
      await ModelCollection<Model>(missing).loadMissing([name]);
      for (final model in missing) {
        // Loaded for `relationships` and `included` only: attributes made
        // from the model's JSON do not hold it.
        model.makeHidden([name]);
      }
    }
    // Declared again: what was declared before the load may hold its absence.
    final loaded = [
      for (final (resource, model) in parents)
        (
          query.declared[resource] = resource.toRelationships(query.request),
          model,
          query.given[resource] ??= {},
        ),
    ];
    for (final name in requested.names) {
      final nested = requested[name]!;
      if (nested.isEmpty) {
        continue;
      }
      final byDefinition = <Object, List<JsonApiResource<Object?>>>{};
      for (final (relationships, model, given) in loaded) {
        final relationship = relationships[name];
        if (relationship == null || !(relationship.isCustom || known(name))) {
          continue;
        }
        final related = given.putIfAbsent(
          name,
          () => relationship._relatedOf(model, name),
        );
        for (final child in switch (related) {
          final List<JsonApiResource<Object?>> many => many,
          final JsonApiResource<Object?> one => [one],
          _ => const <JsonApiResource<Object?>>[],
        }) {
          if (child.resource case final Model found) {
            (byDefinition[found.modelDefinition] ??= []).add(child);
          }
        }
      }
      for (final group in byDefinition.values) {
        await _loadMissing(query, group, nested);
      }
    }
  }

  @override
  Response toResponse(Request request) =>
      super.toResponse(request)..headers.set('content-type', _mediaType);

  @override
  Map<String, Object?> toPayload([Request? request]) {
    final query = JsonApiQuery.of(request);
    final data = resolve(request);
    final included = _unique(_resolveIncludes(query));
    return mergedMembers({
      'data': data,
      if (included.isNotEmpty) 'included': included,
      if (jsonApiInformation.isNotEmpty) 'jsonapi': jsonApiInformation,
    }, filtered(additionalData, request));
  }

  /// Wraps [items], an `Iterable` or any paginator, with [factory].
  static JsonApiCollection<T> collection<T>(
    Object items,
    JsonApiResource<T> Function(T item) factory,
  ) => JsonApiCollection<T>(items, factory);
}

/// Resources under one `data`; paginators add Laravel's `links` and `meta`.
final class JsonApiCollection<T>
    implements JsonSerializable, PreparedResponsable {
  /// A JSON:API document of the items of a list or paginator, each wrapped
  /// by the given factory.
  JsonApiCollection(Object source, JsonApiResource<T> Function(T item) factory)
    : _source = ResourceCollection<T>(source, factory),
      _factory = factory;

  final ResourceCollection<T> _source;
  final JsonApiResource<T> Function(T item) _factory;
  final Map<String, Object?> _additional = <String, Object?>{};
  int? _status;

  late final List<JsonApiResource<T>> _resources = [
    for (final item in _source.items) _factory(item),
  ];

  /// Adds [data] to the top level of the document.
  JsonApiCollection<T> additional(Map<String, Object?> data) {
    _additional.addAll(data);
    return this;
  }

  /// Answers with [status] instead of 200.
  JsonApiCollection<T> withStatus(int status) {
    _status = status;
    return this;
  }

  /// The resource objects of the items.
  List<Map<String, Object?>> resolveItems([Request? request]) => [
    for (final resource in _resources) resource.resolve(request),
  ];

  @override
  Object? toJson() => resolveItems();

  @override
  Future<void> prepare(Request request) =>
      JsonApiResource._loadRequested(_resources, request);

  /// The whole document: `data`, `included`, `links` and `meta`.
  Map<String, Object?> toPayload([Request? request]) {
    final query = JsonApiQuery.of(request);
    final data = resolveItems(request);
    final included = JsonApiResource._unique([
      for (final resource in _resources) ...resource._resolveIncludes(query),
    ]);
    return mergedMembers({
      'data': data,
      ...?_source.paginationMembers(),
      if (included.isNotEmpty) 'included': included,
      if (JsonApiResource.jsonApiInformation.isNotEmpty)
        'jsonapi': JsonApiResource.jsonApiInformation,
    }, _additional);
  }

  @override
  Response toResponse(Request request) =>
      Response.json(toPayload(request), status: _status ?? 200)
        ..headers.set('content-type', _mediaType);
}

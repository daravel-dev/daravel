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

  /// What [resolver], or the loaded relation [name], gives for [parent].
  Object? _relatedOf(Model parent, String name) =>
      switch (isCustom ? resolve(parent) : parent.relations[name]) {
        final JsonApiCollection<Object?> given => given._resources,
        final related => related,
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

  /// How deep `?include=` reaches.
  static int get relationshipDepth => _depth;

  /// Limits how deep `?include=` reaches (5 by default).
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
    final identifiers = <String, Object?>{};
    final requested = _requestedOf(query);
    final relationships = toRelationships(query.request);
    for (final MapEntry(key: name, value: relationship)
        in relationships.entries) {
      final nested =
          requested[name] ??
          (_includesLoaded && model.relationLoaded(name) ? .none : null);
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
        included._requested = nested;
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

      final related = relationship._relatedOf(model, name);
      if (related is Iterable<Object?>) {
        final unique =
            model.modelDefinition.relation(name) is! BelongsToMany<Model>;
        identifiers[name] = {
          'data': [
            for (final child in related)
              if (relationship._resourceOf(child) case final resource?)
                identify(resource, unique: unique),
          ],
        };
      } else {
        final resource = relationship._resourceOf(related);
        identifiers[name] = {
          'data': resource == null ? null : identify(resource, unique: true),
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
  /// and one of a `BelongsToMany` by its content too, which is written out
  /// only when there is another to compare it with.
  static List<Map<String, Object?>> _unique(
    Iterable<(_Include, Map<String, Object?>)> included,
  ) {
    final seen = <(String, String)>{};
    final first = <(String, String), Map<String, Object?>>{};
    final contents = <(String, String), Set<String>>{};
    bool isNew(_Include include, Map<String, Object?> object) {
      final key = (include.id, include.type);
      if (include.unique) {
        return seen.add(key);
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
    for (final resource in resources) {
      // Compiled before the load below, it would miss what that brings.
      resource._includes = null;
    }
    final query = JsonApiQuery.of(request);
    final first = resources.first;
    await _loadMissing(
      query,
      [
        for (final resource in resources)
          if (resource.resource case final Model model) model,
      ],
      first,
      first._requestedOf(query),
    );
  }

  static Future<void> _loadMissing(
    JsonApiQuery query,
    List<Model> models,
    JsonApiResource<Object?> sample,
    IncludedRelations requested,
  ) async {
    if (models.isEmpty) {
      return;
    }
    final relationships = sample.toRelationships(query.request);
    final loadable = [
      for (final name in requested.names)
        if (relationships.containsKey(name) &&
            models.first.modelDefinition.relation(name) != null)
          name,
    ];
    final missing = [
      for (final model in models)
        [
          for (final name in loadable)
            if (!model.relationLoaded(name)) name,
        ],
    ];
    await ModelCollection<Model>(models).loadMissing(loadable);
    for (final (index, model) in models.indexed) {
      // Loaded for `relationships` and `included` only: attributes made from
      // the model's JSON do not hold them.
      if (missing[index].isNotEmpty) {
        model.makeHidden(missing[index]);
      }
    }
    for (final name in requested.names) {
      final nested = requested[name]!;
      final relationship = relationships[name];
      if (nested.isEmpty ||
          relationship == null ||
          !(relationship.isCustom || loadable.contains(name))) {
        continue;
      }
      final byDefinition =
          <Object, (JsonApiResource<Object?> sample, List<Model> models)>{};
      for (final model in models) {
        final related = relationship._relatedOf(model, name);
        for (final child
            in related is Iterable<Object?> ? related : [related]) {
          final resource = relationship._resourceOf(child);
          if (resource?.resource case final Model found) {
            byDefinition
                .putIfAbsent(found.modelDefinition, () => (resource!, []))
                .$2
                .add(found);
          }
        }
      }
      for (final (sample, group) in byDefinition.values) {
        await _loadMissing(query, group, sample, nested);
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

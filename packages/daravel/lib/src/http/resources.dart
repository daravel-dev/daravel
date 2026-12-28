import 'package:meta/meta.dart';

import '../database/orm/model.dart';
import '../database/query/paginator.dart';
import 'entry_map.dart';
import 'merged_members.dart';
import 'request.dart';
import 'response.dart';

/// Marker for attributes omitted by `when`/`whenLoaded` (Laravel
/// `MissingValue`).
final class MissingValue {
  const MissingValue._();
}

/// The single [MissingValue] instance.
const MissingValue missing = MissingValue._();

/// Attributes merged into the parent map (`mergeWhen`).
final class MergeValue {
  /// Merges [values] into the resource's map ([JsonResource.merge]).
  const MergeValue(this.values);

  /// The merged entries.
  final Map<String, Object?> values;
}

/// Shape of a resource payload: the wrapping key (`data`) is global, like
/// Laravel's `JsonResource::$wrap`.
abstract final class ResourceWrapping {
  /// The key wrapping a resource's data (`data`); null for none.
  static String? key = 'data';

  /// Disables the wrapper for single resources and plain collections. The
  /// rows of a page are then under `data`, and so is what is returned with
  /// [JsonResource.additional] or [JsonResource.withMeta] data, as in Laravel.
  static void disable() => key = null;

  /// Wraps resources under [name] instead of `data`
  /// (`JsonResource::wrap`).
  static void wrap(String name) => key = name;
}

/// Transforms a value (usually a [Model]) into its API representation
/// (Laravel `JsonResource`; BLUEPRINT_V2 §7.10.5).
///
/// ```dart
/// final class UserResource extends JsonResource<User> {
///   UserResource(super.resource);
///   @override
///   Map<String, Object?> toArray(Request? request) => {
///     'id': resource.id,
///     'email': resource.email,
///     'posts': whenLoaded('posts', (posts) => PostResource.collection(posts)),
///   };
/// }
/// ```
abstract class JsonResource<T> implements JsonSerializable, Responsable {
  /// A resource presenting [resource].
  JsonResource(this.resource);

  /// The model or value presented.
  final T resource;
  final Map<String, Object?> _additional = <String, Object?>{};
  int? _status;
  final Map<String, String> _headers = <String, String>{};

  /// Attributes of the resource. [request] is `null` when serialised
  /// outside a response (nested in a map, logged, …).
  Map<String, Object?> toArray(Request? request);

  /// Data given to [additional].
  @protected
  Map<String, Object?> get additionalData => _additional;

  /// [data] with missing values dropped, merges flattened and nested resources
  /// resolved.
  @protected
  Map<String, Object?> filtered(Map<String, Object?> data, Request? request) =>
      _filter(data, request);

  /// Top-level data next to the wrapper (Laravel `with()`).
  Map<String, Object?> withMeta(Request? request) => const <String, Object?>{};

  /// Adds top-level data to this response (Laravel `additional()`).
  JsonResource<T> additional(Map<String, Object?> data) {
    _additional.addAll(data);
    return this;
  }

  /// Overrides the response status (`->response()->setStatusCode()`).
  JsonResource<T> withStatus(int status) {
    _status = status;
    return this;
  }

  /// Adds the header [name] to the response.
  JsonResource<T> withHeader(String name, String value) {
    _headers[name] = value;
    return this;
  }

  // ---------------------------------------------------------------------------
  // Conditional attributes
  // ---------------------------------------------------------------------------

  /// [value] when [condition], otherwise [otherwise] or omitted.
  Object? when(
    bool condition,
    Object? Function() value, [
    Object? Function()? otherwise,
  ]) => condition ? value() : (otherwise == null ? missing : otherwise());

  /// [value] unless it is `null` (then omitted).
  Object? whenNotNull(Object? value) => value ?? missing;

  /// The loaded relation [name] (transformed by [value]) or omitted when it
  /// was not eager loaded, so serialising never triggers a lazy query. A
  /// loaded relation that is null stays null: [value] is not called for it.
  Object? whenLoaded(String name, [Object? Function(Object? related)? value]) {
    final model = resource;
    if (model is! Model || !model.relationLoaded(name)) {
      return missing;
    }
    final related = model.relations[name];
    return value == null || related == null ? related : value(related);
  }

  /// The pivot table data when present.
  Object? whenPivotLoaded(Object? Function(Map<String, Object?> pivot) value) {
    final model = resource;
    if (model is! Model || model.pivot == null) {
      return missing;
    }
    return value(model.pivot!);
  }

  /// Merges [values] into the parent map when [condition]. A key that is
  /// there twice keeps the value that comes first, as in Laravel: put a
  /// merge before the entries it is to replace. An entry omitted before it
  /// keeps its key out.
  Object mergeWhen(bool condition, Map<String, Object?> Function() values) =>
      condition ? MergeValue(values()) : missing;

  /// Always merges [values] into the parent map, as [mergeWhen].
  Object merge(Map<String, Object?> values) => MergeValue(values);

  // ---------------------------------------------------------------------------
  // Serialisation
  // ---------------------------------------------------------------------------

  /// Resolved attributes: missing values dropped, merges flattened, nested
  /// resources resolved.
  Map<String, Object?> resolve([Request? request]) =>
      _filter(toArray(request), request);

  @override
  Object? toJson() => resolve();

  /// Payload with wrapper, `withMeta` and `additional` data.
  Map<String, Object?> toPayload([Request? request]) {
    final data = resolve(request);
    final key = ResourceWrapping.key;
    final meta = withMeta(request);
    // Without a wrapper, an item with data beside it is under `data`.
    final bare = key == null
        ? meta.isEmpty && _additional.isEmpty
        : data.containsKey(key);
    final payload = bare
        ? <String, Object?>{...data}
        : <String, Object?>{key ?? 'data': data};
    return mergedMembers(
      mergedMembers(payload, _filter(meta, request)),
      _filter(_additional, request),
    );
  }

  @override
  Response toResponse(Request request) {
    final created = resource is Model && (resource as Model).wasRecentlyCreated;
    return Response.json(
      toPayload(request),
      status: _status ?? (created ? 201 : 200),
      headers: _headers,
    );
  }

  /// Wraps [items] (an `Iterable` or any paginator) with [factory].
  static ResourceCollection<T> collection<T>(
    Object items,
    JsonResource<T> Function(T item) factory,
  ) => ResourceCollection<T>(items, factory);
}

Map<String, Object?> _filter(Map<String, Object?> data, Request? request) {
  final flat = List<Object?>.filled(data.length * 2, null);
  var used = 0;
  // Only a merge can give a key a second time.
  Map<String, Object?>? merged;
  data.forEach((key, value) {
    if (value is MissingValue) {
      return;
    }
    if (value is MergeValue) {
      final all = merged ??= {
        for (var i = 0; i < used; i += 2) flat[i]! as String: flat[i + 1],
      };
      _filter(value.values, request).forEach((name, value) {
        if (data[name] is! MissingValue || !_comesBefore(data, name, key)) {
          all.putIfAbsent(name, () => value);
        }
      });
      return;
    }
    final resolved = _resolveValue(value, request);
    if (merged case final merged?) {
      merged.putIfAbsent(key, () => resolved);
    } else {
      flat[used++] = key;
      flat[used++] = resolved;
    }
  });
  return merged ?? EntryMap(flat, used);
}

/// Whether [key] is before [other] in [data], which holds both.
bool _comesBefore(Map<String, Object?> data, String key, String other) =>
    data.keys.firstWhere((name) => name == key || name == other) == key;

Object? _resolveValue(Object? value, Request? request) => switch (value) {
  JsonResource<Object?>() => value.resolve(request),
  ResourceCollection<Object?>() => value.resolveItems(request),
  Map<String, Object?>() => _filter(value, request),
  List<Object?>() => [
    for (final v in value)
      if (v is! MissingValue) _resolveValue(v, request),
  ],
  _ => value,
};

/// A collection of resources; paginators add Laravel's `links` and `meta`.
final class ResourceCollection<T> implements JsonSerializable, Responsable {
  /// A collection of [source] (a list or a paginator), each item presented
  /// by [factory].
  ResourceCollection(this.source, this.factory) {
    if (source is! Iterable<T> &&
        source is! LengthAwarePaginator<T> &&
        source is! SimplePaginator<T> &&
        source is! CursorPaginator<T>) {
      throw ArgumentError.value(
        source,
        'source',
        'Expected an Iterable<$T> or a paginator of $T.',
      );
    }
  }

  /// The list or paginator.
  final Object source;

  /// Presents one item.
  final JsonResource<T> Function(T item) factory;
  final Map<String, Object?> _additional = <String, Object?>{};
  int? _status;

  /// The items, from a list or a paginator.
  List<T> get items => switch (source) {
    final LengthAwarePaginator<T> page => page.items,
    final SimplePaginator<T> page => page.items,
    final CursorPaginator<T> page => page.items,
    final Iterable<T> list => list.toList(),
    _ => const [],
  };

  /// Adds [data] to the top level of the JSON.
  ResourceCollection<T> additional(Map<String, Object?> data) {
    _additional.addAll(data);
    return this;
  }

  /// Answers with [status] instead of 200.
  ResourceCollection<T> withStatus(int status) {
    _status = status;
    return this;
  }

  /// Every item resolved.
  List<Map<String, Object?>> resolveItems([Request? request]) => [
    for (final item in items) factory(item).resolve(request),
  ];

  @override
  Object? toJson() => resolveItems();

  /// Whether [source] is a paginator, adding `links` and `meta`.
  bool get isPaginated => source is! Iterable<T>;

  /// Laravel's PaginatedResourceResponse: `links` from the URL keys, and
  /// `meta` is the paginator array minus data and URLs (same key order). Null
  /// without a paginator.
  Map<String, Object?>? paginationMembers() {
    final paginated = switch (source) {
      final LengthAwarePaginator<T> page => page.toJson(),
      final SimplePaginator<T> page => page.toJson(),
      final CursorPaginator<T> page => page.toJson(),
      _ => null,
    };
    if (paginated == null) {
      return null;
    }
    const urlKeys = {
      'data',
      'first_page_url',
      'last_page_url',
      'prev_page_url',
      'next_page_url',
    };
    return <String, Object?>{
      'links': <String, Object?>{
        'first': paginated['first_page_url'],
        'last': paginated['last_page_url'],
        'prev': paginated['prev_page_url'],
        'next': paginated['next_page_url'],
      },
      'meta': <String, Object?>{
        for (final entry in paginated.entries)
          if (!urlKeys.contains(entry.key)) entry.key: entry.value,
      },
    };
  }

  /// `{data, links, meta}` for paginators; `{data}` (or a bare list when
  /// wrapping is disabled) otherwise. `data` is what [ResourceWrapping.key]
  /// names.
  Object toPayload([Request? request]) {
    final data = resolveItems(request);
    final extra = <String, Object?>{..._additional};
    final pagination = paginationMembers();
    if (pagination != null) {
      return mergedMembers(<String, Object?>{
        ResourceWrapping.key ?? 'data': data,
        ...pagination,
      }, extra);
    }
    final key = ResourceWrapping.key;
    if (key == null && extra.isEmpty) {
      return data;
    }
    return <String, Object?>{key ?? 'data': data, ...extra};
  }

  @override
  Response toResponse(Request request) =>
      Response.json(toPayload(request), status: _status ?? 200);
}

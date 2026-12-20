import 'package:collection/collection.dart';
import 'package:daravel/daravel.dart' show currentLaravelCompat;
import 'package:test/test.dart';

/// Laravel 13 wire and storage contracts that Daravel locks (BLUEPRINT_V2
/// §11.2). Each value cites the Laravel / Sanctum source it was taken from
/// (laravel/framework `13.x`, laravel/sanctum `4.x`, laravel/laravel `13.x`;
/// Laravel 10 to 12 write the same formats, see ADR-025, but for the `page`
/// of a pagination link, which Laravel 12 added and
/// [isLaravelLengthAwarePaginator] follows),
/// so a change in either framework is traceable. Changing a value here is a
/// compatibility decision and needs an ADR.
abstract final class LaravelContract {
  // -- Errors (Foundation/Exceptions/Handler.php, non-debug) ---------------

  /// `AuthenticationException` default message (401).
  static const String unauthenticated = 'Unauthenticated.';

  /// `AuthorizationException` / `AccessDeniedHttpException` message (403).
  static const String unauthorized = 'This action is unauthorized.';

  /// `ThrottleRequests::buildException` message (429).
  static const String tooManyAttempts = 'Too Many Attempts.';

  /// `convertExceptionToArray()` for non-HTTP exceptions (500).
  static const String serverError = 'Server Error';

  /// `ValidatePostSize` message (413).
  static const String postTooLarge = 'The POST data is too large.';

  /// `ValidationException::summarize` with no messages.
  static const String invalidData = 'The given data was invalid.';

  /// The error key of a failure under a top-level wildcard whose data key
  /// is empty (`{"": {"role": "admin"}}` against `*.role`): `Arr::dot`
  /// joins the empty key into `.role` (`$prefix.$key`, then `.`), and
  /// `ValidationData::extractValuesForWildcards` matches it, since a `*`
  /// becomes `[^\.]*`, which matches nothing as well (`laravel/framework`
  /// 12.x `src/Illuminate/Collections/Arr.php` :184-206,
  /// `src/Illuminate/Validation/ValidationData.php` :54-75).
  static const String emptyKeyErrorKey = '.role';

  /// The data path `in_array` gives a value under an empty top-level key
  /// (`{"": {"allowed": [{"code": "ADMIN"}]}}`): `.allowed.0.code`, which
  /// `in_array:allowed.*.code` does not match (`Str::is`, anchored at the
  /// start; `ValidatesAttributes::validateInArray`, `laravel/framework`
  /// 12.x `src/Illuminate/Validation/Concerns/ValidatesAttributes.php`
  /// :1547-1560, `src/Illuminate/Support/Str.php` :519-551).
  static const String emptyKeyDotPath = '.allowed.0.code';

  /// The error key of a failure under a wildcard whose data key holds a
  /// dot (`{"items": {"a.b": {"role": "admin"}}}` against
  /// `items.*.role`): `Validator::parseData` replaces the `.` and `*` of
  /// every data key with placeholders, so `a.b` is one key that the `*`
  /// matches, and `addFailure` writes the dot back in the key of the
  /// message (`replacePlaceholderInString`, `laravel/framework` 12.x
  /// `src/Illuminate/Validation/Validator.php` :394-447, :1034-1057).
  static const String dottedKeyErrorKey = 'items.a.b.role';

  /// `AbstractRouteCollection::handleMatchedRoute` (404).
  static String routeNotFound(String path) =>
      'The route $path could not be found.';

  /// `AbstractRouteCollection::requestMethodNotAllowed` (405).
  static String methodNotAllowed(
    String method,
    String path,
    List<String> allowed,
  ) =>
      'The $method method is not supported for route $path. '
      'Supported methods: ${allowed.join(', ')}.';

  /// `ModelNotFoundException::setModel` (404 after `prepareException`).
  static String modelNotFound(String model, [List<Object?> ids = const []]) =>
      'No query results for model [$model]'
      '${ids.isEmpty ? '.' : ' ${ids.join(', ')}'}';

  /// `Queue/TimeoutExceededException.php` `forJob` (`$job->resolveName().'
  /// has timed out.'`): the error of a job failed for running past its
  /// timeout, which `Queue/Worker.php` `registerTimeoutHandler` gives to
  /// `markJobAsFailedIfWillExceedMaxAttempts`,
  /// `markJobAsFailedIfWillExceedMaxExceptions` and
  /// `markJobAsFailedIfItShouldFailOnTimeout`, in that order (12.x and
  /// 13.x alike).
  static String jobTimedOut(String name) => '$name has timed out.';

  /// `ValidationException::summarize`: first message plus
  /// `(and N more error[s])`.
  static String validationSummary(List<String> messages) {
    if (messages.isEmpty) {
      return invalidData;
    }
    final more = messages.length - 1;
    if (more == 0) {
      return messages.first;
    }
    return '${messages.first} (and $more more ${more == 1 ? 'error' : 'errors'})';
  }

  /// `ThrottleRequests::getHeaders` on a 429.
  static const List<String> throttleHeaders = <String>[
    'x-ratelimit-limit',
    'x-ratelimit-remaining',
    'retry-after',
    'x-ratelimit-reset',
  ];

  // -- Pagination (Pagination/*.php, lang/en/pagination.php) --------------

  /// `LengthAwarePaginator::toArray()` key order.
  static const List<String> lengthAwarePaginatorKeys = <String>[
    'current_page',
    'data',
    'first_page_url',
    'from',
    'last_page',
    'last_page_url',
    'links',
    'next_page_url',
    'path',
    'per_page',
    'prev_page_url',
    'to',
    'total',
  ];

  /// `Paginator::toArray()` key order (`simplePaginate`) in Laravel 12 and
  /// 13; Laravel 8 to 11 write no `current_page_url` (it came in 12.15.0),
  /// and neither does the paginator under their `COMPAT_LARAVEL_VERSION`.
  static const List<String> simplePaginatorKeys = <String>[
    'current_page',
    'current_page_url',
    'data',
    'first_page_url',
    'from',
    'next_page_url',
    'path',
    'per_page',
    'prev_page_url',
    'to',
  ];

  /// `CursorPaginator::toArray()` key order from Laravel 9; Laravel 8
  /// writes no `next_cursor` or `prev_cursor` (they came in 9.1.0), and
  /// neither does the paginator under `COMPAT_LARAVEL_VERSION=8`.
  static const List<String> cursorPaginatorKeys = <String>[
    'data',
    'path',
    'per_page',
    'next_cursor',
    'next_page_url',
    'prev_cursor',
    'prev_page_url',
  ];

  /// `pagination.previous` / `pagination.next`.
  static const String previousLabel = '&laquo; Previous';

  /// The label of Laravel's next page link.
  static const String nextLabel = 'Next &raquo;';

  /// Page labels of `LengthAwarePaginator::linkCollection()` between the
  /// previous/next links: a port of `UrlWindow` (`null` = `...`).
  static List<int?> urlWindow(int current, int last, {int onEachSide = 3}) {
    List<int> range(int from, int to) => [for (var p = from; p <= to; p++) p];
    if (last < onEachSide * 2 + 8) {
      return range(1, last);
    }
    final window = onEachSide + 4;
    if (current <= window) {
      return [...range(1, window + onEachSide), null, last - 1, last];
    }
    if (current > last - window) {
      return [1, 2, null, ...range(last - (window + onEachSide - 1), last)];
    }
    return [
      1,
      2,
      null,
      ...range(current - onEachSide, current + onEachSide),
      null,
      last - 1,
      last,
    ];
  }

  /// `PaginatedResourceResponse`: `links` keys, and `meta` = paginator array
  /// without `data` and the four URL keys.
  static const List<String> resourceLinksKeys = <String>[
    'first',
    'last',
    'prev',
    'next',
  ];

  /// Paginator keys a resource collection's `meta` leaves out.
  static const Set<String> resourceMetaExcluded = <String>{
    'data',
    'first_page_url',
    'last_page_url',
    'prev_page_url',
    'next_page_url',
  };

  /// `Cursor::encode()` boolean key.
  static const String cursorDirectionKey = '_pointsToNextItems';

  // -- Auth (laravel/sanctum 4.x) -----------------------------------------

  /// `HasApiTokens::createToken` → `NewAccessToken`: `{id}|{prefix}{40
  /// random}{crc32b(random)}`; the table stores `sha256` of everything after
  /// the `|`.
  static final RegExp sanctumPlainTextToken = RegExp(
    r'^(\d+)\|([A-Za-z0-9_]*?)([A-Za-z0-9]{40})([0-9a-f]{8})$',
  );

  /// `bcrypt('password')` from Laravel's historic `UserFactory`
  /// (`$2y$10$`, cost 10).
  static const String bcryptOfPassword =
      r'$2y$10$92IXUNpkjO0rOQ5byMi.Ye4oKoEa3Ro9llC/.og/at2.uheWG/igi';

  /// Default morph class of a model (`tokenable_type`).
  static String morphClass(String model) => 'App\\Models\\$model';

  // -- Queue locks (laravel/framework 12.x, 13.x) -------------------------

  /// `Illuminate\Bus\UniqueLock::getKey` (12.x `src/Illuminate/Bus/
  /// UniqueLock.php` lines 66-77, the same in 13.x) for a job class without
  /// `displayName()`: `'laravel_unique_job:'.get_class($job).':'.$uniqueId`.
  static String uniqueJobLock(String jobClass, String uniqueId) =>
      'laravel_unique_job:$jobClass:$uniqueId';

  /// The same for a job class that defines `displayName()`: its name is
  /// `hash('xxh128', $job->displayName())`. The value PHP 8.2.33 gives for
  /// `hash('xxh128', 'Send invoice to customer #42')`, taken from the
  /// interop harness image (`daravel-interop-laravel-12`, no network).
  static const String uniqueJobLockHashedSample =
      'laravel_unique_job:fea1a00a16e1af75dea119255a9a933a:42';

  /// `Illuminate\Queue\Middleware\WithoutOverlapping::getLockKey` (12.x
  /// lines 41 and 157-168): prefix `laravel-queue-overlap:`, then the job
  /// class and the key, or only the key when `shared()`.
  static String overlapLock(
    String jobClass,
    String key, {
    bool shared = false,
  }) => shared
      ? 'laravel-queue-overlap:$key'
      : 'laravel-queue-overlap:$jobClass:$key';

  /// `Illuminate\Bus\DebounceLock::getKey` (13.x `src/Illuminate/Bus/
  /// DebounceLock.php` lines 159-170; 12.x has none) for a job class without
  /// `displayName()`.
  static String debouncedJobKey(String jobClass, String debounceId) =>
      'laravel_debounced_job:$jobClass:$debounceId';

  /// `DebounceLock::maxWaitExceeded`/`releaseMaxWait` (13.x lines 67 and
  /// 128): the first dispatch of a burst, under the owner's key.
  static String debouncedJobFirstDispatch(String jobClass, String debounceId) =>
      '${debouncedJobKey(jobClass, debounceId)}:first_dispatched_at';

  // -- Dates (Carbon::toJSON) ---------------------------------------------

  /// `2026-01-02T03:04:05.000000Z`: UTC with microseconds.
  static final RegExp jsonDate = RegExp(
    r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z$',
  );

  // -- Schema (laravel/laravel 13.x migrations, DatabaseMigrationRepository,
  //    sanctum migration) -------------------------------------------------

  /// Columns (in order) and nullability of the tables Laravel and Daravel
  /// share. `true` = nullable.
  static const Map<String, Map<String, bool>> sharedTables = {
    'migrations': {'id': false, 'migration': false, 'batch': false},
    'users': {
      'id': false,
      'name': false,
      'email': false,
      'email_verified_at': true,
      'password': false,
      'remember_token': true,
      'created_at': true,
      'updated_at': true,
    },
    'cache': {'key': false, 'value': false, 'expiration': false},
    'cache_locks': {'key': false, 'owner': false, 'expiration': false},
    'jobs': {
      'id': false,
      'queue': false,
      'payload': false,
      'attempts': false,
      'reserved_at': true,
      'available_at': false,
      'created_at': false,
    },
    'job_batches': {
      'id': false,
      'name': false,
      'total_jobs': false,
      'pending_jobs': false,
      'failed_jobs': false,
      'failed_job_ids': false,
      'options': true,
      'cancelled_at': true,
      'created_at': false,
      'finished_at': true,
    },
    'failed_jobs': {
      'id': false,
      'uuid': false,
      'connection': false,
      'queue': false,
      'payload': false,
      'exception': false,
      'failed_at': false,
    },
    'personal_access_tokens': {
      'id': false,
      'tokenable_type': false,
      'tokenable_id': false,
      'name': false,
      'token': false,
      'abilities': true,
      'last_used_at': true,
      'expires_at': true,
      'created_at': true,
      'updated_at': true,
    },
  };

  /// Migration names Laravel records in `migrations.migration`.
  static const Map<String, String> sharedMigrationNames = {
    'cache': '0001_01_01_000001_create_cache_table',
    'jobs': '0001_01_01_000002_create_jobs_table',
    'personal_access_tokens':
        '2019_12_14_000001_create_personal_access_tokens_table',
  };

  /// Indexed columns (single-column indexes or unique constraints) Laravel
  /// creates on the shared tables.
  static const Map<String, List<String>> sharedIndexes = {
    'cache': ['expiration'],
    'cache_locks': ['expiration'],
    'jobs': ['queue'],
    'failed_jobs': ['uuid'],
    'personal_access_tokens': ['token', 'expires_at'],
  };

  // -- Resource routes (Routing/ResourceRegistrar.php) ---------------------

  /// `Route::apiResource('photos', ...)`: method, URI, name.
  static List<(String, String, String)> apiResource(
    String name,
    String parameter,
  ) => [
    ('GET', name, '$name.index'),
    ('POST', name, '$name.store'),
    ('GET', '$name/{$parameter}', '$name.show'),
    ('PUT', '$name/{$parameter}', '$name.update'),
    ('PATCH', '$name/{$parameter}', '$name.update'),
    ('DELETE', '$name/{$parameter}', '$name.destroy'),
  ];
}

/// Matches a Laravel 422 body: exactly `{message, errors}`, the message
/// being the [LaravelContract.validationSummary] of the errors, and (when
/// given) the exact [errors].
Matcher isLaravelValidationError([Map<String, List<String>>? errors]) =>
    predicate<Object?>((body) {
      if (body is! Map<String, Object?>) {
        return false;
      }
      final actual = body['errors'];
      if (body.keys.toList().join(',') != 'message,errors' ||
          actual is! Map<String, Object?>) {
        return false;
      }
      final all = <String>[
        for (final list in actual.values) ...(list! as List<Object?>).cast(),
      ];
      if (body['message'] != LaravelContract.validationSummary(all)) {
        return false;
      }
      return errors == null ||
          const DeepCollectionEquality().equals(actual, errors);
    }, 'a Laravel validation error body');

/// Matches `{"message": message}` and nothing else.
Matcher isLaravelErrorBody(String message) =>
    equals(<String, Object?>{'message': message});

/// Matches a `paginate()` body as Laravel [laravelCompat] writes it
/// (`LengthAwarePaginator::toArray()`): Laravel's key order; `last_page`,
/// `from` and `to` as `total`, `per_page`, `current_page` and the number of
/// rows give them; `prev_page_url` and `next_page_url` set where a page
/// comes before or after; and the `links` of `linkCollection()`.
///
/// The links are the previous link, the `UrlWindow` pages with `...`
/// separators, and the next link. The previous and next links carry
/// `prev_page_url` and `next_page_url`; the links of page 1, of the last
/// page and of the pages before and after the current one carry
/// `first_page_url`, `last_page_url`, `prev_page_url` and `next_page_url`;
/// each page link has a URL of its own; and only the current page is
/// `active`. Laravel 12 (from 12.23) adds the linked page number, `page`,
/// to every link but a separator: Laravel 8 to 11 write
/// `{url, label, active}`, and 12 and 13 `{url, label, page, active}`.
///
/// The window is Laravel's default, three pages on each side of the
/// current one: the body of a paginator built with another `onEachSide`
/// does not match.
///
/// Without [laravelCompat], the matcher reads the `COMPAT_LARAVEL_VERSION`
/// of the active application when it matches ([currentLaravelCompat], 12
/// outside one), the version the application's paginators write.
/// [laravelCompat] is 8 to 13; another number is an [ArgumentError].
Matcher isLaravelLengthAwarePaginator({int? laravelCompat}) {
  if (laravelCompat != null && (laravelCompat < 8 || laravelCompat > 13)) {
    throw ArgumentError.value(laravelCompat, 'laravelCompat', 'use 8 to 13');
  }
  return _LengthAwarePaginatorMatcher(laravelCompat);
}

final class _LengthAwarePaginatorMatcher extends Matcher {
  const _LengthAwarePaginatorMatcher(this._laravel);

  final int? _laravel;

  int get _version => _laravel ?? currentLaravelCompat();

  @override
  bool matches(Object? item, Map<Object?, Object?> matchState) {
    final mismatch = _paginatorMismatch(item, _version);
    if (mismatch == null) {
      return true;
    }
    matchState[_LengthAwarePaginatorMatcher] = mismatch;
    return false;
  }

  @override
  Description describe(Description description) =>
      description.add('a Laravel $_version LengthAwarePaginator body');

  @override
  Description describeMismatch(
    Object? item,
    Description mismatchDescription,
    Map<Object?, Object?> matchState,
    bool verbose,
  ) => mismatchDescription.add(
    '${matchState[_LengthAwarePaginatorMatcher] ?? 'is not one'}',
  );
}

/// Why [body] is not a `paginate()` body of Laravel [laravel], or null when
/// it is one.
String? _paginatorMismatch(Object? body, int laravel) {
  if (body is! Map<String, Object?>) {
    return 'is not a JSON object';
  }
  final keys = body.keys.toList();
  if (!const ListEquality<String>().equals(
    keys,
    LaravelContract.lengthAwarePaginatorKeys,
  )) {
    return 'has the keys $keys, not '
        '${LaravelContract.lengthAwarePaginatorKeys} in this order';
  }
  final {
    'current_page': current,
    'data': data,
    'from': from,
    'last_page': last,
    'per_page': perPage,
    'to': to,
    'total': total,
  } = body;
  if (current is! int ||
      last is! int ||
      perPage is! int ||
      total is! int ||
      data is! List<Object?>) {
    return 'has a current_page, last_page, per_page or total that is not an '
        'integer, or data that is not a list';
  }
  final pages = (total / (perPage < 1 ? 1 : perPage)).ceil();
  if (last != (pages < 1 ? 1 : pages)) {
    return 'has last_page $last for $total rows of $perPage per page';
  }
  final first = data.isEmpty ? null : (current - 1) * perPage + 1;
  final end = data.isEmpty ? null : first! + data.length - 1;
  if (from != first || to != end) {
    return 'has from $from and to $to, not $first and $end, for '
        '${data.length} rows on page $current of $perPage per page';
  }
  final previousUrl = body['prev_page_url'];
  final nextUrl = body['next_page_url'];
  if ((previousUrl is String) != (current > 1) ||
      (nextUrl is String) != (current < last)) {
    return 'has prev_page_url $previousUrl and next_page_url $nextUrl on '
        'page $current of $last';
  }
  return _linksMismatch(body, current, last, laravel);
}

/// Why the `links` of [body] are not those of page [current] of [last] in
/// Laravel [laravel], or null when they are.
String? _linksMismatch(
  Map<String, Object?> body,
  int current,
  int last,
  int laravel,
) {
  final links = body['links'];
  final window = LaravelContract.urlWindow(current, last);
  if (links is! List<Object?> || links.length != window.length + 2) {
    return 'has links that are not the previous link, '
        '${window.length} page links and separators, and the next link';
  }
  final withPage = laravel >= 12;
  final linkKeys = ['url', 'label', if (withPage) 'page', 'active'];
  String? mismatch(
    int index,
    Map<String, Object?> expected,
    List<String> expectedKeys,
  ) {
    final link = links[index];
    if (link is! Map<String, Object?>) {
      return 'has link $index $link, which is not a JSON object';
    }
    final keys = link.keys.toList();
    if (!const ListEquality<String>().equals(keys, expectedKeys)) {
      return 'has link $index with the keys $keys: Laravel $laravel writes '
          '$expectedKeys';
    }
    for (final MapEntry(:key, :value) in expected.entries) {
      if (link[key] != value) {
        return 'has link $index with $key ${link[key]}, not $value';
      }
    }
    return null;
  }

  final previous = mismatch(0, {
    'url': body['prev_page_url'],
    'label': LaravelContract.previousLabel,
    if (withPage) 'page': current > 1 ? current - 1 : null,
    'active': false,
  }, linkKeys);
  if (previous != null) {
    return previous;
  }
  final urls = <String>{};
  for (var i = 0; i < window.length; i++) {
    final page = window[i];
    final found = page == null
        ? mismatch(
            i + 1,
            {'url': null, 'label': '...', 'active': false},
            const ['url', 'label', 'active'],
          )
        : mismatch(i + 1, {
            'label': '$page',
            if (withPage) 'page': page,
            'active': page == current,
          }, linkKeys);
    if (found != null) {
      return found;
    }
    if (page == null) {
      continue;
    }
    final url = (links[i + 1]! as Map<String, Object?>)['url'];
    if (url is! String) {
      return 'has link ${i + 1} to page $page without a url';
    }
    for (final name in [
      if (page == 1) 'first_page_url',
      if (page == last) 'last_page_url',
      if (page == current - 1) 'prev_page_url',
      if (page == current + 1) 'next_page_url',
    ]) {
      if (url != body[name]) {
        return 'has link ${i + 1} to page $page with the url $url, not the '
            '$name ${body[name]}';
      }
    }
    if (!urls.add(url)) {
      return 'has link ${i + 1} to page $page with the url $url of another '
          'page link';
    }
  }
  return mismatch(links.length - 1, {
    'url': body['next_page_url'],
    'label': LaravelContract.nextLabel,
    if (withPage) 'page': current < last ? current + 1 : null,
    'active': false,
  }, linkKeys);
}

/// Matches a paginated `JsonResource::collection` body:
/// `{data, links: {first, last, prev, next}, meta}` with `meta` equal to the
/// paginator array minus `data` and the URL keys.
Matcher isLaravelPaginatedResource(Map<String, Object?> paginatorJson) =>
    predicate<Object?>((body) {
      if (body is! Map<String, Object?>) {
        return false;
      }
      final links = body['links'];
      final meta = body['meta'];
      if (links is! Map<String, Object?> || meta is! Map<String, Object?>) {
        return false;
      }
      final expectedMeta = <String, Object?>{
        for (final entry in paginatorJson.entries)
          if (!LaravelContract.resourceMetaExcluded.contains(entry.key))
            entry.key: entry.value,
      };
      return const ListEquality<String>().equals(
            links.keys.toList(),
            LaravelContract.resourceLinksKeys,
          ) &&
          links['first'] == paginatorJson['first_page_url'] &&
          links['last'] == paginatorJson['last_page_url'] &&
          links['prev'] == paginatorJson['prev_page_url'] &&
          links['next'] == paginatorJson['next_page_url'] &&
          const ListEquality<String>().equals(
            meta.keys.toList(),
            expectedMeta.keys.toList(),
          );
    }, 'a Laravel paginated resource body');

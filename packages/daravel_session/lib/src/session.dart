import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';
import 'package:meta/meta.dart';

import 'handlers.dart';
import 'idempotent_route.dart';

/// One request's session (Laravel's `Illuminate\Session\Store`): a map of
/// attributes loaded from a [SessionHandler] at the start of the request
/// and written back at its end, so a Laravel application sharing the store
/// reads the same session.
///
/// Both of Laravel's formats are read, PHP `serialize()` and JSON. A session
/// is written back in the format it was read in, whatever [serialization]
/// says: rewriting a row in the other format would log the user out of the
/// Laravel application. [serialization] decides for new sessions only.
///
/// As `serialize()` text, attributes whose arrays and objects nest deeper
/// than `phpSerializeMaxDepth` levels are neither read nor written: a
/// stored session that deep starts empty, as one does whose text is not a
/// value `phpUnserialize` reads, and is saved as a new one; [save] of
/// attributes that deep throws [ArgumentError], and the stored session
/// keeps what it held.
///
/// Flash data (`_flash.new`, `_flash.old`), the CSRF token (`_token`) and
/// the previous URL (`_previous.url`) use Laravel's keys.
final class Session implements SessionStore {
  /// A session read through [handler].
  Session({
    required this.name,
    required this.handler,
    String? id,
    this.encrypter,
    this.serialization = 'php',
  }) : _id = id != null && isValidId(id) ? id : generateId(),
       _format = serialization;

  /// Length of a session id and of the CSRF token.
  static const int idLength = 40;

  /// The cookie name.
  final String name;

  /// Reads and writes the payload.
  final SessionHandler handler;

  /// With `SESSION_ENCRYPT`, the encrypter of the payload: Laravel's
  /// `EncryptedStore` stores `Crypt::encrypt(serialize($attributes))`, a
  /// serialized string inside the `Crypt` payload.
  final Encrypter? encrypter;

  /// `php` or `json`: the format of a session that has no stored payload
  /// yet (`SESSION_SERIALIZATION`).
  final String serialization;

  /// Cookies [StartSessionMiddleware] adds to the response, by name: a
  /// `null` value forgets the cookie.
  final Map<String, (String?, Duration?)> queuedCookies = {};

  String _id;
  String _format;
  final Map<String, Object?> _attributes = <String, Object?>{};
  bool _started = false;
  bool _readOnly = false;
  bool _warned = false;
  ServiceUnavailableHttpException? _unavailable;

  /// Why what the visitor's session held is not known, also after a login
  /// made a new one ([SessionOutage.startAnew]).
  ServiceUnavailableHttpException? _unread;

  /// The id and the text [start] read, when they were a session.
  (String id, String payload)? _loaded;

  /// The id and the text of the session the store held when this request last
  /// read or wrote it.
  (String id, String text)? _kept;

  /// Whether an attribute may differ from what [start] read: one was set or
  /// taken out, or a list or a map in there was handed out, which the
  /// application can change in place. While it is false nothing did.
  bool _touched = false;

  /// The id the store held a session under when this request last read or
  /// wrote it: [save] stores nothing once that session is gone.
  String? _stored;

  /// The session whose user this one goes on with under a new id: the one
  /// [start] read, or the one [migrate] left behind.
  String? _before;

  /// The session [migrate] found moved or ended by another request while
  /// somebody was still logged in to this one.
  String? _elsewhere;

  /// The id [migrate] stored the session under before its [save].
  String? _early;
  bool _gone = false;

  /// The `login_<guard>_<sha1>` keys (Laravel's `SessionGuard::getName`)
  /// [start] read, with the ids of the users.
  Map<String, Object?> _users = const {};

  /// Those a login of this request put.
  final Set<String> _loggedIn = {};

  /// The password hashes [SessionOutage.rewriteHash] gave another form: what
  /// was there, and what is there now.
  final Map<String, (Object? from, String to)> _rewritten = {};
  void Function(String change)? _onWrite;

  /// The session id (the cookie value).
  @override
  String get id => _id;

  /// Whether [start] has run.
  bool get isStarted => _started;

  /// Whether the session is read-only (`session.read`, a polling route):
  /// it is never saved, and a change stays in this request.
  bool get isReadOnly => _readOnly;

  /// While the handler looks up whose session it stores: a guard that finds
  /// the user by the remember cookie then must not give the session another id
  /// and other contents under the write that is under way.
  @internal
  bool isBeingStored = false;

  /// Whether the store could not be read at [start]: what the session
  /// holds is not known, so reading or changing it, and [save], throw the
  /// [ServiceUnavailableHttpException] (503) of the handler. A request that
  /// never touches it goes on. False again once a session guard has logged a
  /// user in: that made a new session, which is saved as any other.
  bool get isUnavailable => _unavailable != null;

  /// Whether [save] stored nothing because the session this request read has
  /// ended meanwhile: a logout, or a login that gave it a new id, in another
  /// request. [StartSessionMiddleware] then leaves the browser's cookie as
  /// that request set it.
  bool get isGone => _gone;

  void _check() {
    if (_unavailable case final error?) {
      throw error;
    }
  }

  /// Makes the session read-only after [start]: nothing is written back,
  /// and each change first calls [onWrite] (which may throw), then stays
  /// in this request. [StartSessionMiddleware] makes the session of a
  /// `session.read` route read-only.
  void makeReadOnly({void Function(String change)? onWrite}) {
    _readOnly = true;
    _onWrite = onWrite;
  }

  /// Called before each change: on a read-only session, the `onWrite` of
  /// [makeReadOnly] for the first change (each, while it throws).
  void _writing(String change) {
    _check();
    if (!_readOnly || _warned) {
      return;
    }
    // One that throws (debug mode) throws for every change.
    _onWrite?.call(change);
    _warned = true;
  }

  /// Every attribute, including the framework's `_token`, `_flash` and
  /// `_previous` entries.
  @override
  Map<String, Object?> get all {
    _check();
    _touched = true;
    _own = null;
    return Map.unmodifiable(_attributes);
  }

  /// The session of the current request, or `null` outside one (a job, a
  /// route without `StartSessionMiddleware`).
  static Session? get current {
    try {
      return Container.current.currentScope?.get<Session>();
    } on StateError {
      return null;
    }
  }

  /// 40 alphanumeric characters (Laravel's `isValidId`).
  static bool isValidId(String id) =>
      id.length == idLength && _isAlphanumeric(id);

  static bool _isAlphanumeric(String text) {
    for (var i = 0; i < text.length; i++) {
      final unit = text.codeUnitAt(i);
      if (!((unit >= 0x61 && unit <= 0x7a) ||
          (unit >= 0x41 && unit <= 0x5a) ||
          (unit >= 0x30 && unit <= 0x39))) {
        return false;
      }
    }
    return true;
  }

  /// A new random session id.
  static String generateId() => Str.random(idLength);

  /// Loads the attributes from the handler and makes sure a CSRF token
  /// exists. An id the store does not know (a session that ended, or one the
  /// client made up) is not taken: the session is a new one, with a new id.
  /// A handler that throws [ServiceUnavailableHttpException] leaves
  /// the session [isUnavailable], and the exception is thrown on.
  Future<void> start() async {
    String? payload;
    try {
      payload = await handler.read(_id);
    } on ServiceUnavailableHttpException catch (error) {
      _unavailable = _unread = error;
      rethrow;
    }
    final text = payload == null ? null : await _decrypt(payload);
    final data = text == null ? null : _parse(text);
    if (text == null || _movedId(data) != null) {
      _id = generateId();
    } else {
      _before = _stored = _id;
      if (data != null) {
        _attributes.addAll(data);
        _format = looksPhpSerialized(text) ? 'php' : 'json';
        _loaded = _kept = (_id, text);
        _users = _logins(data);
      }
    }
    if (!has('_token')) {
      regenerateToken();
    }
    _started = true;
  }

  static bool _isLogin(String key) =>
      key.startsWith('login_') && _login.hasMatch(key);

  static Map<String, Object?> _logins(Map<String, Object?> attributes) => {
    for (final MapEntry(:key, :value) in attributes.entries)
      if (_isLogin(key)) key: value,
  };

  static final RegExp _login = RegExp(r'^login_(.+)_[0-9a-f]{40}$');

  /// What [payload] holds, null when it is no session.
  static Map<String, Object?>? _parse(String payload) {
    if (payload.isEmpty) {
      return null;
    }
    try {
      final Object? data = looksPhpSerialized(payload)
          ? phpUnserialize(payload)
          : jsonDecode(payload);
      return data is Map
          ? {for (final MapEntry(:key, :value) in data.entries) '$key': value}
          : null;
    } on FormatException {
      // An unreadable session starts empty, as Laravel's does.
      return null;
    }
  }

  String _serialize(Map<String, Object?> attributes) =>
      _format == 'json' ? jsonEncode(attributes) : phpSerialize(attributes);

  /// [payload] in the clear, empty when it cannot be decrypted
  /// (`EncryptedStore::prepareForUnserialize`: an empty session).
  Future<String> _decrypt(String payload) async {
    if (encrypter == null || payload.isEmpty) {
      return payload;
    }
    try {
      return await encrypter!.decrypt<String>(payload);
    } on DecryptException {
      return '';
    }
  }

  Future<String> _encrypted(Map<String, Object?> attributes) =>
      _sealed(_serialize(attributes));

  Future<String> _sealed(String text) async =>
      encrypter == null ? text : await encrypter!.encrypt(text);

  /// The key of the entry that says under which new id a session goes on. It
  /// is in the store of servers of other versions too: it cannot change.
  static const String _movedTo = '__daravel_moved_to';

  /// The new id, when [data] is such an entry: that key alone, with an id. A
  /// session always holds more (its token), whatever names it uses.
  static String? _movedId(Map<String, Object?>? data) =>
      switch (data?[_movedTo]) {
        final String id when data!.length == 1 && isValidId(id) => id,
        _ => null,
      };

  /// Where that entry is, for the session [id] was before: an id as any
  /// other to the store, and none a visitor can use ([start]).
  static String _forwarding(String id) =>
      '${sha1.convert(utf8.encode('moved:$id'))}';

  /// Where a logout says that the session [id] has ended, when it was not
  /// there to be deleted.
  static String _ending(String id) =>
      '${sha1.convert(utf8.encode('ended:$id'))}';

  /// What the session [id] is now: its present id, another one
  /// when it moved ([migrate]), and what it holds. Null when it ended.
  Future<(String, Map<String, Object?>)?> _follow(String id) async {
    final passed = <String>[];
    // As often as a session changes its id while one request runs.
    for (var hops = 0; hops < 20; hops++) {
      if (await handler.read(id) case var payload?) {
        if (passed.isNotEmpty) {
          for (final old in passed) {
            if (await handler.read(_ending(old)) != null) {
              return null;
            }
          }
          // It may have ended while the places were read.
          final now = await handler.read(id);
          if (now == null) {
            continue;
          }
          payload = now;
        }
        return (id, _parse(await _decrypt(payload)) ?? const {});
      }
      final next = await _movedFrom(id);
      if (next == null) {
        break;
      }
      passed.add(id);
      id = next;
    }
    return null;
  }

  /// The logins [start] read that are still in this session, other than those
  /// this request made itself.
  List<String> get _usersKept => [
    for (final key in _users.keys)
      if (_attributes.containsKey(key) && !_loggedIn.contains(key)) key,
  ];

  /// Whether a [save] that failed lost something the request did, asked
  /// after it. Not when the store still holds this session as the request
  /// found it: the aged flash data (what was flashed is shown once more) and
  /// the longer life are all that is missing, and with [visited] the
  /// [previousUrl], which the middleware set and not the route. Neither when a
  /// session from before `auth.session` ran lacked the password hash of a user
  /// in it, or had it in another form: the next request writes it. One of
  /// another password is a change. Compared by content, so a list or a map
  /// changed in place counts.
  bool lostChanges({bool visited = false}) {
    if (_loaded case (final id, final payload) when id == _id) {
      final found = Session(name: name, handler: handler, id: id)
        .._attributes.addAll(_parse(payload)!)
        ..ageFlashData();
      final written = {
        for (final MapEntry(:key, value: (from, to)) in _rewritten.entries)
          if (found._attributes[key] == from && _attributes[key] == to) key,
        for (final key in found._attributes.keys)
          if (_login.firstMatch(key) case final login?)
            if ('password_hash_${login[1]}' case final hash
                when !found._attributes.containsKey(hash))
              hash,
      };
      String content(Session session) => _serialize({
        for (final MapEntry(:key, :value) in session._attributes.entries)
          if (!written.contains(key) && (!visited || key != '_previous'))
            key: value,
      });
      return content(found) != content(this);
    }
    return true;
  }

  /// Takes out the users whom another request has logged out meanwhile: they
  /// must not live on under a new id. A login of this request stands. Whether
  /// there was one.
  Future<bool> _dropEnded() async {
    final users = _usersKept;
    final before = _before;
    if (before == null || users.isEmpty) {
      return false;
    }
    final now = (await _follow(before))?.$2 ?? const {};
    users.removeWhere((key) => now[key] == _attributes[key]);
    users.forEach(_attributes.remove);
    return users.isNotEmpty;
  }

  /// Ages the flash data and writes the attributes back. A read-only
  /// session ([isReadOnly]) is not saved, and neither is one that ended while
  /// this request ran ([isGone]): it would log in again whom a logout has
  /// just logged out.
  ///
  /// One whose attributes are what the store holds already is not written
  /// again where the [handler] can renew it ([RenewingSessionHandler]): it
  /// lives as long as if it had been, and what another request wrote
  /// meanwhile stays.
  Future<void> save({Request? request}) async {
    _check();
    if (_readOnly || _gone) {
      return;
    }
    if (_stored != _id) {
      if (await _dropEnded() && _loggedIn.isEmpty) {
        _gone = true;
        return;
      }
    }
    ageFlashData();
    var text = _unchanged ? null : _serialize(_attributes);
    if (_kept case (final id, final kept)
        when id == _id && _stored == id && (text ?? kept) == kept) {
      switch (await _renew()) {
        case true:
          _early = null;
          _started = false;
          return;
        case false:
          _gone = true;
          return;
        case null:
      }
    }
    text ??= _serialize(_attributes);
    var payload = await _sealed(text);
    if (_stored != _id) {
      await handler.write(_id, payload, request: request);
      // A logout may have come between the look and the write.
      if (await _dropEnded()) {
        if (_loggedIn.isEmpty) {
          await _destroy(_id);
          _gone = true;
          return;
        }
        text = _serialize(_attributes);
        payload = await _sealed(text);
        await handler.write(_id, payload, request: request);
      }
      _stored = _id;
    } else if (!await _replace(payload, request)) {
      _gone = true;
      return;
    }
    _kept = (_id, text);
    _early = null;
    _started = false;
  }

  /// Whether the attributes are still those [start] read.
  bool get _unchanged => !_touched && _loaded != null;

  /// Gives the session in the store its whole life again: whether it is still
  /// there, or null when it has to be written for that.
  Future<bool?> _renew() async {
    final handler = this.handler;
    if (handler is! RenewingSessionHandler) {
      return null;
    }
    if (encrypter case final encrypter? when encrypter.keys.length > 1) {
      // It may be encrypted with a key that is on its way out: written again,
      // it outlives that key.
      return null;
    }
    return handler.renew(_id);
  }

  Future<bool> _replace(String payload, Request? request) async {
    final handler = this.handler;
    if (handler is ReplacingSessionHandler) {
      return handler.replace(_id, payload, request: request);
    }
    if (await handler.read(_id) == null) {
      return false;
    }
    await handler.write(_id, payload, request: request);
    return true;
  }

  /// Ends the session under [old] and keeps it under [id], and says so at the
  /// place of [old] ([_follow]). False when another request has ended or moved
  /// it, or ends it meanwhile.
  ///
  /// [old] goes first: of several requests one alone deletes it, so one alone
  /// writes its place, and a table with one row per user takes the new row. A
  /// logout that comes before the new one is there leaves its mark
  /// ([_endMoved]), which is looked for last: either that logout finds the
  /// new session, or this finds the mark.
  Future<bool> _move(String old) async {
    if (!await _destroy(old)) {
      return false;
    }
    await handler.write(_forwarding(old), await _encrypted({_movedTo: _id}));
    await handler.write(
      _id,
      await _encrypted(_attributes),
      request: AuthScope.request(),
    );
    if (await handler.read(_ending(old)) == null) {
      return true;
    }
    await _destroy(_id);
    return false;
  }

  /// The new id of the session that was [old], as the place of [old] has it.
  Future<String?> _movedFrom(String old) async {
    final entry = await handler.read(_forwarding(old));
    return entry == null ? null : _movedId(_parse(await _decrypt(entry)));
  }

  /// Ends the session that was [old] and has moved, when this request logs
  /// out: with the users this one had, and no login since.
  Future<void> _endMoved(String old) async {
    if (_users.isEmpty || _attributes.keys.any(_isLogin)) {
      return;
    }
    // It may be on its way to the new id, or move once more.
    for (var hops = 0; hops < 20; hops++) {
      // In the form of a moved one, which no visitor can use ([start]).
      await handler.write(_ending(old), await _encrypted({_movedTo: _id}));
      final next = await _movedFrom(old);
      if (next == null) {
        return;
      }
      if (await handler.read(next) case final payload?) {
        final now = _parse(await _decrypt(payload)) ?? const {};
        if (!_logins(now).entries.every((e) => _users[e.key] == e.value) ||
            await _destroy(next)) {
          return;
        }
      }
      old = next;
    }
  }

  Future<bool> _destroy(String id) async {
    final handler = this.handler;
    if (handler is ReplacingSessionHandler) {
      return handler.remove(id);
    }
    final held = await handler.read(id) != null;
    await handler.destroy(id);
    return held;
  }

  // -- Attributes -----------------------------------------------------------

  /// Whether [key] holds a non-null value.
  @override
  bool has(String key) => _lookup(key).$2 != null;

  /// Whether [key] is set, even to null.
  @override
  bool exists(String key) => _lookup(key).$1;

  /// Whether [key] is not set.
  bool missing(String key) => !exists(key);

  /// The value of [key] (dotted), or [fallback].
  @override
  T? get<T>(String key, [T? fallback]) {
    final value = _get(key);
    return value is T ? value : fallback;
  }

  /// Sets [key] to [value].
  @override
  void put(String key, Object? value) => _set(key, value);

  /// Gets [key] and forgets it.
  T? pull<T>(String key, [T? fallback]) {
    final value = get<T>(key, fallback);
    forget(key);
    return value;
  }

  /// Appends [value] to the list under [key]; a PHP array with a gap in its
  /// numbers, which is a map here, gets it under the next one.
  void push(String key, Object? value) {
    put(key, switch (_lookup(key).$2) {
      final List<Object?> list => [...list, value],
      // A PHP array with a gap in its numbers, or with names.
      final Map<Object?, Object?> map => <String, Object?>{
        ..._named(map),
        '${_next(map)}': value,
      },
      _ => <Object?>[value],
    });
  }

  /// The number PHP gives an item that is added to [map]; an error, as there,
  /// when the largest there is is taken.
  static int _next(Map<Object?, Object?> map) {
    final last = map.keys.fold(-1, (n, key) => max(n, _place('$key') ?? -1));
    if (last == 0x7fffffffffffffff) {
      throw StateError(
        'Cannot add an element to the array: the next element is already '
        'occupied.',
      );
    }
    return last + 1;
  }

  /// Adds [amount] to the integer at [key], which may be text that is a
  /// number, as PHP adds to it, and returns it.
  int increment(String key, [int amount = 1]) {
    final held = switch (get<Object>(key)) {
      final String text =>
        int.tryParse(text, radix: 10) ?? double.tryParse(text),
      final other => other,
    };
    final number = switch (held) {
      final int number => number,
      // Further on, an int is not what the double says.
      final double number when number.abs() <= 1 << 53 => number.toInt(),
      _ => 0,
    };
    final value = number + amount;
    put(key, value);
    return value;
  }

  /// Subtracts [amount] from the integer at [key] and returns it.
  int decrement(String key, [int amount = 1]) => increment(key, -amount);

  /// The value of [key], or [value]'s, put there, when it is missing or null.
  T remember<T>(String key, T Function() value) {
    if (has(key)) {
      return get<T>(key) as T;
    }
    final created = value();
    put(key, created);
    return created;
  }

  /// Removes [key].
  void forget(String key) => _remove(key);

  /// Removes every value.
  void flush() {
    _writing('flush()');
    _touched = true;
    _attributes.clear();
  }

  // -- Flash data -----------------------------------------------------------

  /// Keeps [value] for the next request only.
  void flash(String key, [Object? value = true]) {
    put(key, value);
    push('_flash.new', key);
    _removeFromOldFlash([key]);
  }

  /// Keeps [value] for this request only.
  void now(String key, Object? value) {
    put(key, value);
    push('_flash.old', key);
  }

  /// Keeps every flashed value for one more request.
  void reflash() {
    _mergeNewFlashes(_stringList('_flash.old'));
    put('_flash.old', <Object?>[]);
  }

  /// Keeps the given flashed [keys] for one more request.
  void keep(List<String> keys) {
    _mergeNewFlashes(keys);
    _removeFromOldFlash(keys);
  }

  /// Laravel's `ageFlashData`: forgets last request's flash data and
  /// marks this request's as old.
  void ageFlashData() {
    if (_lookup('_flash.old').$2 case List(isEmpty: true)) {
      if (_lookup('_flash.new').$2 case List(isEmpty: true)) {
        _writing("put('_flash.old')");
        return;
      }
    }
    for (final key in _stringList('_flash.old')) {
      forget(key);
    }
    put('_flash.old', _stringList('_flash.new'));
    put('_flash.new', <Object?>[]);
  }

  void _mergeNewFlashes(List<String> keys) {
    final merged = <Object?>{..._stringList('_flash.new'), ...keys}.toList();
    put('_flash.new', merged);
  }

  void _removeFromOldFlash(List<String> keys) {
    put('_flash.old', [
      for (final key in _stringList('_flash.old'))
        if (!keys.contains(key)) key,
    ]);
  }

  /// The names under [key]: a map when Laravel left a gap in its numbers
  /// (`array_unique`, `array_diff`).
  List<String> _stringList(String key) => switch (_lookup(key).$2) {
    final List<Object?> items => [for (final item in items) '$item'],
    final Map<Object?, Object?> items => [
      for (final item in items.values) '$item',
    ],
    _ => [],
  };

  // -- Token, id and previous URL --------------------------------------------

  /// The CSRF token.
  @override
  String? get token => get<String>('_token');

  /// Gives the session a new CSRF token.
  void regenerateToken() => put('_token', Str.random(idLength));

  /// Gives the session a new id, keeping its data (Laravel's
  /// `regenerate`); with [destroy] the old record is deleted.
  Future<void> regenerate({bool destroy = false}) async {
    await migrate(destroy: destroy);
    regenerateToken();
  }

  /// A new id without a new token (Laravel's `migrate`). A read-only
  /// session destroys nothing.
  Future<void> migrate({bool destroy = false}) async {
    _writing('a new id');
    // Not when a handler ends the session of someone else.
    if (identical(current, this)) {
      warnOfIdempotentRoute();
    }
    final old = _id;
    _id = generateId();
    // One this request stored itself has nobody else who knows its id.
    if ((destroy || _early == old) && !_readOnly && _stored == old) {
      _before = old;
      _stored = _early = null;
      if (_usersKept.isNotEmpty) {
        if (await _move(old)) {
          _before = _stored = _early = _id;
        } else {
          _elsewhere = old;
        }
      } else if (!await _destroy(old)) {
        await _endMoved(old);
      }
    } else if (_elsewhere case final moved? when destroy && !_readOnly) {
      // The last of several guards logs out now, or the whole session ends.
      await _endMoved(moved);
    }
  }

  /// Empties the session and gives it a new id (logout). One that could not
  /// be read cannot be ended: a [ServiceUnavailableHttpException]. Runs to its
  /// end also when the request is cancelled meanwhile.
  Future<void> invalidate() => CancellationToken.uncancellable(() async {
    checkEnds();
    flush();
    await migrate(destroy: true);
    _format = serialization;
  });

  /// Flashes validation [messages] under [bag]. A PHP session gets Laravel's
  /// `ViewErrorBag`: `ShareErrorsFromSession` passes on anything truthy, so
  /// an array would fail with `getBags() on array` on a page Laravel renders.
  void flashErrors(
    Map<String, List<String>> messages, {
    String bag = 'default',
  }) {
    flash(
      'errors',
      _format == 'php'
          ? PhpObject(r'Illuminate\Support\ViewErrorBag', {
              '\x00*\x00bags': {
                bag: PhpObject(r'Illuminate\Support\MessageBag', {
                  '\x00*\x00messages': messages,
                  '\x00*\x00format': ':message',
                }),
              },
            })
          // `Store::prepareErrorBagForSerialization`: `marshalErrors` reads
          // these two keys back on Laravel 13.
          : {
              bag: {'format': ':message', 'messages': messages},
            },
    );
  }

  /// The validation errors a failed request flashed, by field, whichever
  /// application flashed them.
  @override
  Map<String, Object?> get errors {
    var bag = get<Object>('errors');
    if (bag is PhpObject) {
      final bags = bag.properties['\x00*\x00bags'];
      final messages = bags is Map ? bags['default'] : null;
      bag = messages is PhpObject
          ? messages.properties['\x00*\x00messages']
          : null;
    } else if (bag is Map) {
      final entry = bag['default'];
      bag = entry is Map ? entry['messages'] ?? entry : entry;
    }
    return bag is Map
        ? {for (final MapEntry(:key, :value) in bag.entries) '$key': value}
        : const {};
  }

  /// `old('name')`: the input of the failed request; `old('user.name')` that
  /// of a field in another.
  @override
  T? old<T>(String key, [T? fallback]) {
    final input = _get('_old_input');
    final (named, own) = _entry(input, key);
    final value = named ? own : _walk(input, key.split('.')).$2;
    return value is T ? value : fallback;
  }

  /// The previous URL, for `back()`.
  String? get previousUrl => get<String>('_previous.url');

  /// Sets the previous URL.
  set previousUrl(String? url) => put('_previous.url', url);

  /// The URL a guest was going to when the `auth` middleware sent them to
  /// the login page (Laravel's `url.intended`, read by
  /// `redirect()->intended()`). See [RequestSession.redirectIntended].
  String? get intendedUrl => get<String>('url.intended');

  /// Sets the intended URL (Laravel's `redirect()->setIntendedUrl()`).
  set intendedUrl(String? url) => put('url.intended', url);

  // -- Dot-notation storage ---------------------------------------------------
  //
  // `_flash.new` is stored as PHP does: `['_flash' => ['new' => [...]]]`.

  /// The value of [key], for the application.
  Object? _get(String key) {
    final value = _lookup(key).$2;
    if (!_isPlain(value)) {
      _touched = true;
      _own = null;
    }
    return value;
  }

  /// The maps and lists in the session that nobody else holds: copies that
  /// [_container] made. None once the application has been given a map or a
  /// list, which may be one of them or have one in it. Held weakly: one that
  /// was forgotten is gone.
  Expando<bool>? _own;

  static bool _isPlain(Object? value) => switch (value) {
    null || String() || num() || bool() => true,
    _ => false,
  };

  /// Whether [a] and [b] are stored as the same text, as far as that can be
  /// said at a glance.
  static bool _isSame(Object? a, Object? b) => switch (b) {
    null => a == null,
    String() || bool() => a == b,
    // 1 == 1.0, and they are not the same in a store.
    int() => a is int && a == b,
    _ => false,
  };

  (bool, Object?) _lookup(String key) {
    _check();
    return _walk(_attributes, key.split('.'));
  }

  static (bool, Object?) _walk(Object? node, Iterable<String> parts) {
    for (final part in parts) {
      final (found, child) = _entry(node, part);
      if (!found) {
        return (false, null);
      }
      node = child;
    }
    return (true, node);
  }

  /// The entry [part] of [node]: of a list the item at that place, since a
  /// PHP array with the keys 0, 1, 2, ... is one here.
  static (bool, Object?) _entry(Object? node, String part) {
    if (node is Map) {
      return (node.containsKey(part), node[part]);
    }
    final at = _place(part);
    return node is List && at != null && at < node.length
        ? (true, node[at])
        : (false, null);
  }

  /// The place in a list that [part] names: a number as PHP takes one for an
  /// array key, so neither `01` nor `-1`.
  static int? _place(String part) =>
      _number.hasMatch(part) ? int.tryParse(part) : null;

  static final RegExp _number = RegExp(r'^(0|[1-9][0-9]{0,18})$');

  /// A copy of [map], with its keys as a dotted one names them.
  static Map<String, Object?> _named(Map<Object?, Object?> map) => {
    for (final MapEntry(:key, :value) in map.entries) '$key': value,
  };

  /// The entries of [list] by their numbers, without the one at [except].
  static Map<String, Object?> _numbered(List<Object?> list, {int? except}) => {
    for (var i = 0; i < list.length; i++)
      if (i != except) '$i': list[i],
  };

  void _set(String key, Object? value) {
    _writing("put('$key')");
    final parts = key.split('.');
    if (_isLogin(parts.first)) {
      _loggedIn.add(parts.first);
    }
    _assign(parts, value);
  }

  /// The map or list that the last of [parts] is in, made when it is missing,
  /// for a change. It and those around it are copies: the application may hold
  /// what is there, or it takes no change. One that is [_own] stays, or many
  /// changes in a row would copy all of it each time.
  Object _container(List<String> parts) {
    Object node = _attributes;
    for (var i = 0; i < parts.length - 1; i++) {
      final (_, child) = _entry(node, parts[i]);
      final isOwn = (child is Map || child is List) && _own?[child!] == true;
      final Object next = switch (child) {
        final Map<Object?, Object?> map => isOwn ? map : _named(map),
        // A map once its keys are no longer 0, 1, 2, ...
        final List<Object?> list => switch (_place(parts[i + 1])) {
          final at? when at <= list.length =>
            isOwn ? list : List<Object?>.of(list),
          _ => _numbered(list),
        },
        _ => <String, Object?>{},
      };
      if (!identical(next, child)) {
        _store(node, parts[i], next);
        (_own ??= Expando<bool>())[next] = true;
      }
      node = next;
    }
    return node;
  }

  void _assign(List<String> parts, Object? value) {
    final node = _container(parts);
    final (found, held) = _entry(node, parts.last);
    if (!found || !_isSame(held, value)) {
      _store(node, parts.last, value);
      _touched = true;
    }
  }

  static void _store(Object node, String part, Object? value) {
    if (node is List<Object?>) {
      final at = _place(part)!;
      at < node.length ? node[at] = value : node.add(value);
    } else if (node is Map<Object?, Object?>) {
      node[part] = value;
    }
  }

  void _remove(String key) {
    _writing("forget('$key')");
    final parts = key.split('.');
    if (!_walk(_attributes, parts).$1) {
      return;
    }
    final node = _container(parts);
    if (node is List<Object?>) {
      final at = _place(parts.last)!;
      if (at == node.length - 1) {
        node.removeLast();
      } else {
        // As in PHP, the items after it keep their numbers.
        _assign(
          parts.sublist(0, parts.length - 1),
          _numbered(node, except: at),
        );
      }
    } else if (node is Map<Object?, Object?>) {
      node.remove(parts.last);
    }
    _touched = true;
  }
}

/// What the session guard and the middleware ask about a session whose store
/// could not be read ([Session.start]), or whose user has a new password.
extension SessionOutage on Session {
  /// The error of the store, when what the visitor's session holds is not
  /// known: who was logged in there may still be.
  ServiceUnavailableHttpException? get outage => _unread;

  /// Makes this a new session with a new id, for a login while it is
  /// [Session.isUnavailable]. The one the visitor had is not touched: nobody
  /// knows what it holds. A read-only session stays as it is.
  void startAnew() {
    if (_unavailable == null || _readOnly) {
      return;
    }
    _unavailable = null;
    _id = Session.generateId();
    regenerateToken();
    _started = true;
  }

  /// Puts [hash] under [key], where the same password has another form: that
  /// of another `COMPAT_LARAVEL_VERSION` or `APP_KEY`. The next request can do
  /// it as well, so [Session.lostChanges] does not count it.
  void rewriteHash(String key, String hash) {
    final from = _attributes[key];
    if (from != hash) {
      put(key, hash);
      _rewritten[key] = (from, hash);
    }
  }

  /// Empties this session and ends it under the id it was read with, for a new
  /// one of a guest. False when it is not there any more: another request
  /// has moved or ended it, and this one is [Session.isGone]. Unlike a logout
  /// it does not end a session that has moved.
  Future<bool> endHere() async {
    flush();
    final old = _id;
    _id = Session.generateId();
    _format = serialization;
    regenerateToken();
    if (_stored != old) {
      return true;
    }
    _stored = _early = null;
    if (await _destroy(old)) {
      return true;
    }
    _gone = true;
    return false;
  }

  /// Throws [outage]: a logout would leave the session of the visitor as it
  /// is, also after a login of this request made another one.
  void checkEnds() {
    if (_unread case final error?) {
      throw error;
    }
  }
}

/// `request.session`: the session started by `StartSessionMiddleware`.
extension RequestSession on Request {
  /// The request's session; throws [StateError] when no session middleware
  /// ran for this route.
  Session get session {
    final session = attributes[sessionAttribute];
    if (session is Session) {
      return session;
    }
    throw StateError(
      'No session on this request: put StartSessionMiddleware (the '
      "'session' alias or the 'web' group) on the route.",
    );
  }

  /// The session, or `null` when none was started.
  Session? get sessionOrNull => attributes[sessionAttribute] as Session?;

  /// Laravel's `redirect()->intended($fallback)`: a redirect to the URL the
  /// guest was going to before the login page ([Session.intendedUrl],
  /// which it forgets), else to [fallback]. For the route that logs in:
  ///
  /// ```dart
  /// if (await guard.attempt(credentials)) {
  ///   return request.redirectIntended(fallback: '/dashboard');
  /// }
  /// ```
  ///
  /// The stored URL is followed only when it is a path of this site (one
  /// `/`, not `//` or `/\`) or an absolute URL of its origin
  /// ([Request.isSameOrigin]); anything else, set by hand or by another
  /// application sharing the session, goes to [fallback].
  Response redirectIntended({String fallback = '/', int status = 302}) {
    final intended = session.pull<Object?>('url.intended');
    return Response.redirect(
      intended is String && _ownUrl(intended) ? intended : fallback,
      status: status,
    );
  }

  bool _ownUrl(String url) {
    if (url.startsWith('/')) {
      return !url.startsWith('//') &&
          !url.contains(r'\') &&
          !url.codeUnits.any((unit) => unit <= 0x20 || unit == 0x7f);
    }
    return isSameOrigin(url);
  }

  /// Key of the session in [Request.attributes].
  static const String sessionAttribute = SessionStore.attribute;
}

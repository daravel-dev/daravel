import 'package:meta/meta.dart';

import 'query/sql_effect.dart';
import 'query_executor.dart' show SqlDialect;

/// How the body of a transaction ended it, with SQL of its own.
enum BodyEnd {
  /// It has not.
  none,

  /// What was open is saved.
  saved,

  /// It was rolled back, also at a `COMMIT`.
  rolledBack,

  /// It has ended, and nobody can say how.
  unknown,
}

/// The executor of a transaction whose driver sees how the body ends it.
abstract interface class SeenEnds {
  /// What it has seen of the transaction that runs, or of the last one.
  BodyEnds get ends;

  /// Asks the server whether the transaction is still open, when nothing has
  /// said so since an error that may have ended it; null when there is nothing
  /// to ask. Called once the body has returned, so it has caught that error.
  Future<void>? settleEnds();
}

/// How the body of a transaction ended it last.
///
/// One rule for every driver. What the server or the library says of its own
/// state comes first, before and after each statement of the body. The text
/// decides what kind of end it was, and what has happened between two answers.
/// Where neither can say it, the end is [BodyEnd.unknown], which is an error
/// for the caller and never a success. A `COMMIT` with nothing open does
/// nothing, so the end before it stays the last one.
final class BodyEnds {
  /// For a connection of [dialect].
  BodyEnds(this.dialect);

  /// How the texts are read.
  final SqlDialect dialect;

  _State _state = _State();

  /// The last end so far.
  BodyEnd get last => _state.last;

  /// What ended it and, where that is not plain, why it counts as lost: for an
  /// error.
  String? get reason => _state.reason;

  /// How the work done since this was last asked has ended, whatever came after
  /// it: the first end since. [BodyEnd.none] when there was none.
  @internal
  BodyEnd takeFirst() {
    final first = _state.first;
    _state.first = BodyEnd.none;
    return first;
  }

  /// Whether a transaction is open, as far as is known.
  bool get isOpen => _state.isOpen;

  /// Notes that one is open behind an answer, or none.
  set isOpen(bool value) => _state.isOpen = value;

  /// What may have ended the transaction as it failed, until an answer says
  /// whether one is open.
  ({BodyEnd how, String? name})? _doubt;

  /// Whether only the server can say if the last end has saved what was open.
  bool get isInDoubt => switch (_doubt?.how) {
    null => false,
    BodyEnd.unknown => true,
    // Success either way, unless the end before it was none.
    _ => last != BodyEnd.none && last != BodyEnd.saved,
  };

  /// Whether it is not known yet if a statement that failed has ended the
  /// transaction. One that may end it as well should not be sent before that is.
  bool get hasDoubt => _doubt != null;

  /// Before the body of another transaction, which is open.
  void begin() {
    _state = _State();
    _doubt = null;
  }

  /// Notes an end that the server has told by itself, at the statement [name].
  void ended(BodyEnd how, String? name, {bool isRefused = false}) =>
      _state.end(how, name, isRefused: isRefused);

  /// Notes that a statement was answered that neither ends a transaction nor
  /// begins one, and whether one is open behind it; null when nobody says.
  void answered({required bool? isOpen}) {
    if (isOpen != null && (isOpen != _state.isOpen || _doubt != null)) {
      _answered(const EndSteps([]), isOpen, null);
    }
  }

  /// Notes what [sql] has done: a statement of the body, or with [isScript] any
  /// number of them. The server has answered it, or told an error ([hasFailed]).
  ///
  /// [isOpen] is what is known of the state behind it: whether a transaction is
  /// open, null when nobody says; [isFailed] whether PostgreSQL has it in a
  /// failed state. [answers] says the same behind each answer, from a server
  /// that tells it. [mayBeRolledBack] is for an error at which the server may
  /// have rolled back all of it, [mayBeOfCommit] for one that a `COMMIT` in a
  /// script can have met.
  void ran(
    String sql, {
    required bool isScript,
    required bool? isOpen,
    bool isFailed = false,
    bool hasFailed = false,
    List<bool>? answers,
    bool mayBeRolledBack = false,
    bool mayBeOfCommit = false,
  }) {
    final steps = SqlEffect.isPlain(sql, isScript: isScript)
        ? const EndSteps([EndStep(EndStepKind.none)])
        : SqlEffect.endSteps(sql, dialect, isScript: isScript);
    if (!steps.endNothing) {
      // This may have ended the transaction as well, or have begun another:
      // nobody will say any more what the one before did.
      giveUp();
    }
    if (!hasFailed) {
      _answered(steps, isOpen, answers);
    } else if (answers == null) {
      _failedSomewhere(steps, isOpen, mayBeOfCommit: mayBeOfCommit);
    } else {
      _failedBehind(steps, answers, mayBeRolledBack: mayBeRolledBack);
    }
    _state.isFailed = isFailed;
  }

  /// Once the server was asked and [isInDoubt] still: nobody can say it.
  void giveUp() {
    if (_doubt case final doubt?) {
      final how = isInDoubt ? BodyEnd.unknown : doubt.how;
      _doubt = null;
      _state.end(how, doubt.name);
      if (how == BodyEnd.unknown) {
        _state.isOpen = false; // So a COMMIT is not taken for one that saves.
      }
    }
  }

  void _answered(EndSteps steps, bool? isOpen, List<bool>? answers) {
    if (_doubt case final doubt? when isOpen != null) {
      _doubt = null;
      if (!isOpen) {
        _state.end(doubt.how, doubt.name);
      }
      _state.isOpen = isOpen;
    }
    final aligned = answers == null ? null : _aligned(steps, answers);
    if (aligned != null) {
      for (final (step, states) in aligned) {
        _state.run(step, dialect, states);
      }
    } else {
      final before = _state.copy();
      for (final step in steps.all) {
        _state.run(step, dialect);
      }
      if (before.isOpen &&
          isOpen == true &&
          !_state.isOpen &&
          !steps.restMayBegin &&
          !steps.all.any((step) => step.mayBegin)) {
        // Nothing here begins another, so it is still the one from before: what
        // looks like an end is none for the server.
        _state = before;
      } else if (isOpen != null) {
        _state.agree(isOpen: isOpen);
      }
    }
    if (aligned == null && steps.mayReplace) {
      _state.end(BodyEnd.unknown, null);
    }
  }

  /// [steps] have failed on their way, and nobody says how far they came: what
  /// fits the state behind it counts, of all that can have happened.
  void _failedSomewhere(
    EndSteps steps,
    bool? isOpen, {
    required bool mayBeOfCommit,
  }) {
    if (isOpen != null) {
      _doubt = null; // Closed, it counts as lost: this may have done it too.
    }
    final worlds = <_State>[];
    final world = _state.copy();
    void fits(_State one) {
      if (isOpen == null || one.isOpen == isOpen) {
        worlds.add(one);
      }
    }

    for (final (i, step) in steps.all.indexed) {
      fits(world.copy()); // It failed at this one.
      if (i == steps.read && !world.isOpen) {
        if (steps.restMayBegin) {
          fits(world.copy()..isOpen = true); // Or in one that it began here.
        }
        if (step.hasRollback) {
          final behind = world.copy()..end(BodyEnd.unknown, null);
          fits(behind); // Or behind that.
          if (steps.restMayBegin) {
            fits(behind.copy()..isOpen = true); // Or in the one after it.
          }
        }
      }
      if (world.isOpen && isOpen == false) {
        if (i == steps.read) {
          fits(world.copy()..close(BodyEnd.unknown, step.name));
        } else if (mayBeOfCommit &&
            (step.kind == EndStepKind.saves ||
                step.kind == EndStepKind.savesAndBegins)) {
          fits(world.copy()..close(BodyEnd.rolledBack, step.name));
        }
      }
      if (dialect == SqlDialect.sqlite &&
          !world.isOpen &&
          step.kind == EndStepKind.rollsBack) {
        // SQLite refuses it, and it is the last end as on the other servers.
        fits(world.copy()..end(BodyEnd.rolledBack, step.name));
      }
      world.run(step, dialect);
    }
    if (steps.mayReplace) {
      fits(world.copy()..end(BodyEnd.unknown, null));
    }
    if (worlds.isEmpty) {
      // It ended at the error itself. SQLite tells that error at the end.
      if (_state.isOpen && isOpen == false && dialect != SqlDialect.sqlite) {
        _state.end(BodyEnd.unknown, steps.all.firstOrNull?.name);
      }
      _state.isOpen = isOpen ?? _state.isOpen;
      return;
    }
    // Also by an end before these, if it did not come to the next.
    final lost = worlds
        .where((one) => one.last != BodyEnd.saved && one.last != BodyEnd.none)
        .toList();
    if (lost.isNotEmpty && lost.length < worlds.length) {
      _state = lost.last..end(BodyEnd.unknown, lost.last.name, isPart: true);
    } else {
      _state =
          lost.lastOrNull ??
          worlds.lastWhere(
            (one) => one.ends > _state.ends,
            orElse: () => worlds.last,
          );
    }
    if (isOpen != null) {
      _state.agree(isOpen: isOpen); // As it has it already.
    }
  }

  /// The statement behind those with [answers] has failed.
  void _failedBehind(
    EndSteps steps,
    List<bool> answers, {
    required bool mayBeRolledBack,
  }) {
    final all = steps.all;
    final several = all.indexWhere(_isSeveral);
    final known = several < 0 ? all.length : several;
    for (var i = 0; i < known && i < answers.length; i++) {
      _state.run(all[i], dialect, [answers[i]]);
    }
    final List<EndStep> failed;
    if (answers.length > known && known < all.length) {
      // Within a procedure or what cannot be read, or behind it.
      failed = all.sublist(known);
      _state.run(_together(failed), dialect, answers.sublist(known));
    } else {
      failed = [if (answers.length < all.length) all[answers.length]];
    }
    if (!_state.isOpen) {
      return;
    }
    final ends = [
      for (final step in failed)
        if (!step.endsNothing) step,
    ];
    if (mayBeRolledBack || ends.isNotEmpty) {
      final saves =
          !mayBeRolledBack &&
          ends.every(
            (step) =>
                step.kind == EndStepKind.changesSchema ||
                step.kind == EndStepKind.begins ||
                step.kind == EndStepKind.maySave,
          );
      // A COMMIT that fails rolls back; a CREATE commits before it fails.
      _doubt = (
        how: saves ? BodyEnd.saved : BodyEnd.unknown,
        name: ends.firstOrNull?.name,
      );
    }
  }

  /// Whether a server may give several answers to [step].
  static bool _isSeveral(EndStep step) =>
      step.kind == EndStepKind.mayEnd || step.kind == EndStepKind.maySave;

  /// One step for [steps], whose answers cannot be told apart.
  static EndStep _together(List<EndStep> steps) => EndStep(
    steps.any((step) => step.mayRollBack)
        ? EndStepKind.mayEnd
        : EndStepKind.maySave,
    name: steps.firstWhere((step) => !step.endsNothing).name,
    hasRollback: steps.any((step) => step.hasRollback),
    mayChain: steps.any((step) => step.mayChain),
  );

  /// The [answers] to each of [steps]: from the front to the first that may
  /// give several, and from the back to the last of those. Null when they do
  /// not fit.
  static List<(EndStep, List<bool>)>? _aligned(
    EndSteps steps,
    List<bool> answers,
  ) {
    final all = steps.all;
    if (answers.length == all.length) {
      return [
        for (final (i, step) in all.indexed) (step, [answers[i]]),
      ];
    }
    final first = all.indexWhere(_isSeveral);
    final last = all.lastIndexWhere(_isSeveral);
    final behind = all.length - 1 - last;
    if (first < 0 || answers.length < first + behind) {
      return null;
    }
    final rest = answers.length - behind;
    return [
      for (var i = 0; i < first; i++) (all[i], [answers[i]]),
      (_together(all.sublist(first, last + 1)), answers.sublist(first, rest)),
      for (var i = 0; i < behind; i++) (all[last + 1 + i], [answers[rest + i]]),
    ];
  }
}

/// What has become of a transaction.
final class _State {
  BodyEnd last = BodyEnd.none;

  /// See [BodyEnds.takeFirst].
  BodyEnd first = BodyEnd.none;

  /// The words of what ended it.
  String? name;

  /// How often it, and those begun after it, have ended.
  int ends = 0;

  /// Whether the last end was a `COMMIT` that the server refused, and whether
  /// it is one of a script that failed.
  bool _isRefused = false;
  bool _isPart = false;

  bool isOpen = true;

  /// Whether PostgreSQL has it in a failed state: a `COMMIT` rolls back then.
  bool isFailed = false;

  /// What may have ended it since the state was known.
  final List<EndStep> _unsure = [];

  /// SQLite: the savepoints that are set, when the first of them has begun the
  /// transaction that is open; the `RELEASE` of that one saves. Null when none
  /// has, or one is not known by its name.
  List<String>? _savepoints;

  _State copy() => _State()
    ..last = last
    ..first = first
    ..name = name
    ..ends = ends
    .._isRefused = _isRefused
    .._isPart = _isPart
    ..isOpen = isOpen
    ..isFailed = isFailed
    .._savepoints = _savepoints?.toList()
    .._unsure.addAll(_unsure);

  String? get reason => switch (last) {
    BodyEnd.none => null,
    _ when _isPart =>
      '${name ?? 'a statement'} as SQL, in a script that failed (it is not '
          'known how far it came)',
    _ when _isRefused =>
      '$name as SQL, which the server answered with ROLLBACK',
    BodyEnd.unknown => '$_words (it is not known whether that saved the work)',
    _ => _words,
  };

  String get _words => name == null ? 'a statement of its own' : '$name as SQL';

  void end(
    BodyEnd how,
    String? name, {
    bool isRefused = false,
    bool isPart = false,
  }) {
    last = how;
    if (first == BodyEnd.none) {
      first = how;
    }
    this.name = name;
    ends++;
    _isRefused = isRefused;
    _isPart = isPart;
    _unsure.clear();
    _savepoints = null;
  }

  void close(BodyEnd how, String? name) {
    end(how, name);
    isOpen = false;
  }

  /// [step] has run, and behind each of its answers a transaction was open or
  /// not, as [states] say. Without any only the text tells.
  void run(EndStep step, SqlDialect dialect, [List<bool> states = const []]) {
    final wasOpen = isOpen;
    var after = isOpen;
    var hasClosed = false;
    var hasStayed = false;
    for (final state in states) {
      hasClosed = hasClosed || after && !state;
      hasStayed = hasStayed || after && state;
      after = state;
    }
    final told = states.isEmpty ? null : after;
    void commits() {
      if (!wasOpen) {
        return;
      }
      end(
        isFailed ? BodyEnd.rolledBack : BodyEnd.saved,
        step.name,
        isRefused: isFailed,
      );
    }

    switch (step.kind) {
      case EndStepKind.none || EndStepKind.goesBack:
        if (step.kind == EndStepKind.goesBack) {
          _isSetAt(step.savepoint, isKept: true);
        }
        if (told != null) {
          agree(isOpen: told);
        }
      case EndStepKind.saves:
        commits();
        isOpen = told ?? false;
      case EndStepKind.savesAndBegins:
        commits();
        isOpen = told ?? true;
      case EndStepKind.rollsBack:
        end(BodyEnd.rolledBack, step.name);
        isOpen = told ?? false;
      case EndStepKind.rollsBackAndBegins:
        end(BodyEnd.rolledBack, step.name);
        isOpen = told ?? true;
      case EndStepKind.begins:
        if (dialect.isMySqlFamily) {
          commits();
        } else if (dialect == SqlDialect.sqlite && _unsure.isNotEmpty) {
          // It refuses one within another: a RELEASE has ended that before.
          agree(isOpen: false);
        }
        _savepoints = null;
        isOpen = told ?? true;
      case EndStepKind.changesSchema:
        commits();
        isOpen = told ?? false;
      case EndStepKind.setsSavepoint:
        if (step.savepoint case final name?) {
          wasOpen ? _savepoints?.add(name) : _savepoints = [name];
        } else {
          _savepoints = null;
        }
        isOpen = told ?? true;
      case EndStepKind.releases
          when _savepoints != null && _isSetAt(step.savepoint) == 0:
        commits();
        isOpen = told ?? false;
      case EndStepKind.releases || EndStepKind.maySave || EndStepKind.mayEnd:
        if (hasClosed) {
          _unsure.add(step);
          isOpen = true;
          agree(isOpen: false);
          isOpen = after;
        } else if (!wasOpen && step.hasRollback || hasStayed && step.mayChain) {
          end(BodyEnd.unknown, step.name);
          isOpen = after;
        } else if (told != null) {
          isOpen = told;
        } else if (isOpen) {
          _unsure.add(step);
        }
    }
    isFailed = false; // Else only a ROLLBACK or a COMMIT would have run.
  }

  /// Where the savepoint [name] is in [_savepoints], the last of that name.
  /// Those behind it are gone, and with [isKept] only those. Null when nobody
  /// can say.
  int? _isSetAt(String? name, {bool isKept = false}) {
    final all = _savepoints;
    final at = name == null || all == null ? -1 : all.lastIndexOf(name);
    if (at < 0) {
      _savepoints = null;
      return null;
    }
    all!.length = isKept ? at + 1 : at;
    return at;
  }

  /// Whether one is open is known now, whatever the text says.
  void agree({required bool isOpen}) {
    if (this.isOpen && !isOpen) {
      final kinds = {for (final step in _unsure) step.kind};
      if (kinds.contains(EndStepKind.mayEnd) || kinds.isEmpty) {
        end(BodyEnd.unknown, _unsure.lastOrNull?.name);
      } else {
        // Also the RELEASE of a savepoint that has begun one on SQLite: it
        // saves, as the COMMIT behind a BEGIN does.
        end(BodyEnd.saved, _unsure.last.name);
      }
    }
    _unsure.clear();
    this.isOpen = isOpen;
  }
}

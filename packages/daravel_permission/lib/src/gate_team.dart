import 'dart:async';

import 'package:daravel/daravel.dart';

/// The team of a permission check, read once: none without teams.
typedef CallTeam = ({Object? team});

final Object _gateTeam = Object();

/// Runs [check] with [team] as the team the permission gate hook reads
/// when a check is asked for in it: the permission middleware read the
/// team as they were entered, and decide in it whatever is set while the
/// user is resolved.
///
/// It holds in the scope [check] was started in only: a scope opened
/// inside it (a job run from a policy, `Container.runScoped`) has a team
/// of its own, and its checks read that one.
Future<T> withGateTeam<T>(Object? team, Future<T> Function() check) => runZoned(
  check,
  zoneValues: {
    _gateTeam: (team: team, scope: Container.currentOrNull?.currentScope),
  },
);

/// The team [withGateTeam] gave, or null outside it or in another scope.
CallTeam? gateTeam() => switch (Zone.current[_gateTeam]) {
  (team: final Object? team, scope: final Object? scope)
      when identical(scope, Container.currentOrNull?.currentScope) =>
    (team: team),
  _ => null,
};

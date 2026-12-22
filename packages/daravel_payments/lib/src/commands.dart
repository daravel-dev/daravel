import 'dart:io';

import 'package:dartisan_cli/dartisan_cli.dart';

import 'payments.dart';

/// The `payment:*` commands, for `bootstrap/commands.dart`.
const List<CommandFactory> paymentCommands = [PaymentCheckCommand.new];

/// `payment:check <order_id>`: asks the gateway where the payment is and
/// applies the answer, for a webhook that never arrived. With `--starting`,
/// for every payment whose gateway was asked over 15 minutes ago and whose
/// answer is not recorded.
final class PaymentCheckCommand extends DaravelCommand {
  /// The `dartisan payment:check` command.
  PaymentCheckCommand(super.createApp) {
    argParser.addFlag(
      'starting',
      negatable: false,
      help:
          'Check every payment that was started over 15 minutes ago and has '
          'no answer of its gateway.',
    );
  }

  @override
  String get name => 'payment:check';

  @override
  String get description =>
      'Ask the gateway about a payment and bring the record up to date.';

  @override
  String get invocation => 'dartisan payment:check <order_id> | --starting';

  @override
  Future<int> run() => withApp((app) async {
    final rest = argResults!.rest;
    if (argResults!.flag('starting')) {
      var failed = false;
      for (final payment in await Payment.manager.starting()) {
        try {
          await _check(payment.orderId, payment.gateway);
        } on Exception catch (error) {
          // The others are not to wait for this one.
          failed = true;
          stderr.writeln('${payment.orderId} (${payment.gateway}): $error');
        }
      }
      return failed ? 1 : 0;
    }
    if (rest.isEmpty) {
      usageException('Give the order id: dartisan payment:check ORDER-42');
    }
    if (await _check(rest.first)) {
      return 0;
    }
    stderr.writeln('No payment recorded for ${rest.first}.');
    return 1;
  });

  Future<bool> _check(String orderId, [String? gateway]) async {
    final before = await Payment.manager.find(orderId, gateway: gateway);
    if (before == null) {
      return false;
    }
    final outcome = await Payment.manager.reconcile(
      orderId,
      gateway: before.gateway,
    );
    final after = (await Payment.manager.find(
      orderId,
      gateway: before.gateway,
    ))!;
    stdout.writeln(
      '$orderId (${before.gateway}): ${_state(before)} → '
      '${_state(after)} (${outcome.name})',
    );
    return true;
  }

  static String _state(PaymentRecord payment) =>
      payment.starting ? 'starting' : payment.status.name;
}

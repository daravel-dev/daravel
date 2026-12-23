// As daravel_http_suite_test.dart: Daravel's WebSocket and realtime tests, on
// the engine's own core. relic_native does not serve WebSockets.
// ignore_for_file: experimental_member_use
@Timeout(Duration(minutes: 2))
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/src/native_transport.dart';
import 'package:test/test.dart';

import '../../daravel/test/http/realtime_test.dart' as realtime;
import '../../daravel/test/http/websocket_client_close_test.dart'
    as websocket_client_close;
import '../../daravel/test/http/websocket_close_grace_test.dart'
    as websocket_close_grace;
import '../../daravel/test/http/websocket_compression_test.dart'
    as websocket_compression;
import '../../daravel/test/http/websocket_counts_mid_session_test.dart'
    as websocket_counts_mid_session;
import '../../daravel/test/http/websocket_deflate_offer_test.dart'
    as websocket_deflate_offer;
import '../../daravel/test/http/websocket_guard_test.dart' as websocket_guard;
import '../../daravel/test/http/websocket_guard_differential_test.dart'
    as websocket_guard_differential;
import '../../daravel/test/http/websocket_guard_memory_test.dart'
    as websocket_guard_memory;
import '../../daravel/test/http/websocket_guard_protocol_test.dart'
    as websocket_guard_protocol;
import '../../daravel/test/http/websocket_handshake_headers_test.dart'
    as websocket_handshake_headers;
import '../../daravel/test/http/websocket_log_context_test.dart'
    as websocket_log_context;
import '../../daravel/test/http/websocket_ping_timer_test.dart'
    as websocket_ping_timer;
import '../../daravel/test/http/websocket_refusal_response_test.dart'
    as websocket_refusal_response;
import '../../daravel/test/http/websocket_session_end_test.dart'
    as websocket_session_end;
import '../../daravel/test/http/websocket_session_end_socket_test.dart'
    as websocket_session_end_socket;
import '../../daravel/test/http/websocket_unparsed_test.dart'
    as websocket_unparsed;
import '../../daravel/test/http/websocket_unread_test.dart' as websocket_unread;
import '../../daravel/test/http/websocket_upgrade_refused_body_test.dart'
    as websocket_upgrade_refused_body;
import '../../daravel/test/http/websocket_upgrade_request_test.dart'
    as websocket_upgrade_request;
import '../../daravel/test/http/websocket_upgrade_terminate_test.dart'
    as websocket_upgrade_terminate;
import 'support/backend.dart';

void main() {
  final env = Platform.environment;
  final why = !onCore
      ? 'HTTP_NATIVE_BACKEND=core runs them'
      : env['DARAVEL_ENGINE'] != 'native' ||
            env['DARAVEL_TEST_TRANSPORT'] != 'socket'
      ? 'Run with DARAVEL_ENGINE=native DARAVEL_TEST_TRANSPORT=socket'
      : backendUnavailable();
  if (why != null) {
    test("Daravel's WebSocket tests on the native core", () {}, skip: why);
    return;
  }
  ServerTransport.registerForTests(
    NativeTransport.engineName,
    chunkedTransport,
  );
  group('http/realtime_test.dart', realtime.main);
  group('http/websocket_client_close_test.dart', websocket_client_close.main);
  group('http/websocket_close_grace_test.dart', websocket_close_grace.main);
  group('http/websocket_compression_test.dart', websocket_compression.main);
  group(
    'http/websocket_counts_mid_session_test.dart',
    websocket_counts_mid_session.main,
  );
  group('http/websocket_deflate_offer_test.dart', websocket_deflate_offer.main);
  group('http/websocket_guard_test.dart', websocket_guard.main);
  group(
    'http/websocket_guard_differential_test.dart',
    websocket_guard_differential.main,
  );
  group('http/websocket_guard_memory_test.dart', websocket_guard_memory.main);
  group(
    'http/websocket_guard_protocol_test.dart',
    websocket_guard_protocol.main,
  );
  group(
    'http/websocket_handshake_headers_test.dart',
    websocket_handshake_headers.main,
  );
  group('http/websocket_log_context_test.dart', websocket_log_context.main);
  group('http/websocket_ping_timer_test.dart', websocket_ping_timer.main);
  group(
    'http/websocket_refusal_response_test.dart',
    websocket_refusal_response.main,
  );
  group('http/websocket_session_end_test.dart', websocket_session_end.main);
  group(
    'http/websocket_session_end_socket_test.dart',
    websocket_session_end_socket.main,
  );
  group('http/websocket_unparsed_test.dart', websocket_unparsed.main);
  group('http/websocket_unread_test.dart', websocket_unread.main);
  group(
    'http/websocket_upgrade_refused_body_test.dart',
    websocket_upgrade_refused_body.main,
  );
  group(
    'http/websocket_upgrade_request_test.dart',
    websocket_upgrade_request.main,
  );
  group(
    'http/websocket_upgrade_terminate_test.dart',
    websocket_upgrade_terminate.main,
  );
}

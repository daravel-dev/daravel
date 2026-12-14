// Runs Daravel's HTTP tests on the relic engine (#762): the same files
// as on dart:io, through sockets, with this package's engine registered
// for every application they build.
// What differs is skipped by the tests themselves (`dartIoOnly`, in
// packages/daravel/test/http/support/engine.dart), with the reason the
// deployment guide lists. Left out: the WebSocket and realtime files
// (WebSockets are served by dart:io only), load shedding (not applied on
// this engine yet, #753), the files that start a server process of their
// own, and those that read fixtures relative to packages/daravel.
// ignore_for_file: experimental_member_use
@Timeout(Duration(minutes: 2))
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_relic_native/src/preflight.dart';
import 'package:daravel_relic_native/src/relic_transport.dart';
import 'package:test/test.dart';

import '../../daravel/test/http/body_default_limit_socket_test.dart'
    as http_body_default_limit_socket;
import '../../daravel/test/http/body_limit_ceiling_test.dart'
    as http_body_limit_ceiling;
import '../../daravel/test/http/cache_headers_test.dart' as http_cache_headers;
import '../../daravel/test/http/chunked_body_limit_test.dart'
    as http_chunked_body_limit;
import '../../daravel/test/http/client_disconnect_socket_test.dart'
    as http_client_disconnect_socket;
import '../../daravel/test/http/client_redirect_test.dart'
    as http_client_redirect;
import '../../daravel/test/http/client_retry_test.dart' as http_client_retry;
import '../../daravel/test/http/client_test.dart' as http_client;
import '../../daravel/test/http/compress_socket_test.dart'
    as http_compress_socket;
import '../../daravel/test/http/cookies_test.dart' as http_cookies;
import '../../daravel/test/http/download_bytes_test.dart'
    as http_download_bytes;
import '../../daravel/test/http/engine_body_limits_test.dart'
    as http_engine_body_limits;
import '../../daravel/test/http/exception_pipeline_test.dart'
    as http_exception_pipeline;
import '../../daravel/test/http/file_response_test.dart' as http_file_response;
import '../../daravel/test/http/forwarded_headers_socket_test.dart'
    as http_forwarded_headers_socket;
import '../../daravel/test/http/forwarded_port_socket_test.dart'
    as http_forwarded_port_socket;
import '../../daravel/test/http/graceful_drain_test.dart'
    as http_graceful_drain;
import '../../daravel/test/http/graceful_server_socket_test.dart'
    as http_graceful_server_socket;
import '../../daravel/test/http/header_limits_socket_test.dart'
    as http_header_limits_socket;
import '../../daravel/test/http/idle_timeout_socket_test.dart'
    as http_idle_timeout_socket;
import '../../daravel/test/http/input_vars_limit_test.dart'
    as http_input_vars_limit;
import '../../daravel/test/http/isolate_sizing_test.dart'
    as http_isolate_sizing;
import '../../daravel/test/http/json_api_test.dart' as http_json_api;
import '../../daravel/test/http/json_stream_test.dart' as http_json_stream;
import '../../daravel/test/http/kernel_test.dart' as http_kernel;
import '../../daravel/test/http/maintenance_cache_driver_test.dart'
    as http_maintenance_cache_driver;
import '../../daravel/test/http/maintenance_mode_test.dart'
    as http_maintenance_mode;
import '../../daravel/test/http/malformed_request_socket_test.dart'
    as http_malformed_request_socket;
import '../../daravel/test/http/method_override_routes_test.dart'
    as http_method_override_routes;
import '../../daravel/test/http/method_override_routing_test.dart'
    as http_method_override_routing;
import '../../daravel/test/http/method_override_test.dart'
    as http_method_override;
import '../../daravel/test/http/middleware_test.dart' as http_middleware;
import '../../daravel/test/http/middleware_tokens_test.dart'
    as http_middleware_tokens;
import '../../daravel/test/http/multipart_limits_env_test.dart'
    as http_multipart_limits_env;
import '../../daravel/test/http/multipart_part_headers_test.dart'
    as http_multipart_part_headers;
import '../../daravel/test/http/multipart_socket_test.dart'
    as http_multipart_socket;
import '../../daravel/test/http/multipart_test.dart' as http_multipart;
import '../../daravel/test/http/outbound_limits_test.dart'
    as http_outbound_limits;
import '../../daravel/test/http/php_json_encoder_test.dart'
    as http_php_json_encoder;
import '../../daravel/test/http/php_json_test.dart' as http_php_json;
import '../../daravel/test/http/proxy_guards_test.dart' as http_proxy_guards;
import '../../daravel/test/http/rate_limiter_test.dart' as http_rate_limiter;
import '../../daravel/test/http/request_body_lifecycle_test.dart'
    as http_request_body_lifecycle;
import '../../daravel/test/http/request_hostile_values_test.dart'
    as http_request_hostile_values;
import '../../daravel/test/http/request_id_trust_test.dart'
    as http_request_id_trust;
import '../../daravel/test/http/request_input_test.dart' as http_request_input;
import '../../daravel/test/http/request_method_body_test.dart'
    as http_request_method_body;
import '../../daravel/test/http/resources_test.dart' as http_resources;
import '../../daravel/test/http/response_headers_socket_test.dart'
    as http_response_headers_socket;
import '../../daravel/test/http/response_json_bytes_test.dart'
    as http_response_json_bytes;
import '../../daravel/test/http/response_write_outcome_test.dart'
    as http_response_write_outcome;
import '../../daravel/test/http/server_engine_drain_response_test.dart'
    as http_server_engine_drain_response;
import '../../daravel/test/http/server_engine_test.dart' as http_server_engine;
import '../../daravel/test/http/server_transport_test.dart'
    as http_server_transport;
import '../../daravel/test/http/shadow_parity_test.dart' as http_shadow_parity;
import '../../daravel/test/http/slow_body_socket_test.dart'
    as http_slow_body_socket;
import '../../daravel/test/http/static_files_test.dart' as http_static_files;
import '../../daravel/test/http/stream_json_socket_test.dart'
    as http_stream_json_socket;
import '../../daravel/test/http/streamed_body_scope_test.dart'
    as http_streamed_body_scope;
import '../../daravel/test/http/throttle_key_bound_test.dart'
    as http_throttle_key_bound;
import '../../daravel/test/http/unread_body_socket_test.dart'
    as http_unread_body_socket;
import '../../daravel/test/http/upstream_proxy_test.dart'
    as http_upstream_proxy;
import '../../daravel/test/conformance/http_conformance_test.dart'
    as conformance_http_conformance;
import '../../daravel/test/security/bearer_token_test.dart'
    as security_bearer_token;
import '../../daravel/test/security/slash_trimming_test.dart'
    as security_slash_trimming;

void main() {
  final env = Platform.environment;
  if (env['DARAVEL_ENGINE'] != 'relic' ||
      env['DARAVEL_TEST_TRANSPORT'] != 'socket') {
    test(
      "Daravel's HTTP tests on the relic engine",
      () {},
      skip:
          'Run with DARAVEL_ENGINE=relic DARAVEL_TEST_TRANSPORT=socket (CI '
          'does).',
    );
    return;
  }
  if (relicUnavailableReason() case final reason?) {
    test("Daravel's HTTP tests on the relic engine", () {}, skip: reason);
    return;
  }
  // Every application these files build serves on the engine. Chunked
  // request bodies are let through (HTTP_RELIC_CHUNKED_BODIES=true) so
  // the files that send them test the engine; relic_engine_test.dart
  // tests the default, which refuses them.
  ServerTransport.registerForTests(
    RelicTransport.engineName,
    (env) => RelicTransport(
      chunkedBodies: true,
      inlineBody: env.integer(
        'HTTP_RELIC_INLINE_BODY',
        RelicTransport.defaultInlineBody,
      ),
    ),
  );
  group(
    'http/body_default_limit_socket_test.dart',
    http_body_default_limit_socket.main,
  );
  group('http/body_limit_ceiling_test.dart', http_body_limit_ceiling.main);
  group('http/cache_headers_test.dart', http_cache_headers.main);
  group('http/chunked_body_limit_test.dart', http_chunked_body_limit.main);
  group(
    'http/client_disconnect_socket_test.dart',
    http_client_disconnect_socket.main,
  );
  group('http/client_redirect_test.dart', http_client_redirect.main);
  group('http/client_retry_test.dart', http_client_retry.main);
  group('http/client_test.dart', http_client.main);
  group('http/compress_socket_test.dart', http_compress_socket.main);
  group('http/cookies_test.dart', http_cookies.main);
  group('http/download_bytes_test.dart', http_download_bytes.main);
  group('http/engine_body_limits_test.dart', http_engine_body_limits.main);
  group('http/exception_pipeline_test.dart', http_exception_pipeline.main);
  group('http/file_response_test.dart', http_file_response.main);
  group(
    'http/forwarded_headers_socket_test.dart',
    http_forwarded_headers_socket.main,
  );
  group(
    'http/forwarded_port_socket_test.dart',
    http_forwarded_port_socket.main,
  );
  group('http/graceful_drain_test.dart', http_graceful_drain.main);
  group(
    'http/graceful_server_socket_test.dart',
    http_graceful_server_socket.main,
  );
  group('http/header_limits_socket_test.dart', http_header_limits_socket.main);
  group('http/idle_timeout_socket_test.dart', http_idle_timeout_socket.main);
  group('http/input_vars_limit_test.dart', http_input_vars_limit.main);
  group('http/isolate_sizing_test.dart', http_isolate_sizing.main);
  group('http/json_api_test.dart', http_json_api.main);
  group('http/json_stream_test.dart', http_json_stream.main);
  group('http/kernel_test.dart', http_kernel.main);
  group(
    'http/maintenance_cache_driver_test.dart',
    http_maintenance_cache_driver.main,
  );
  group('http/maintenance_mode_test.dart', http_maintenance_mode.main);
  group(
    'http/malformed_request_socket_test.dart',
    http_malformed_request_socket.main,
  );
  group(
    'http/method_override_routes_test.dart',
    http_method_override_routes.main,
  );
  group(
    'http/method_override_routing_test.dart',
    http_method_override_routing.main,
  );
  group('http/method_override_test.dart', http_method_override.main);
  group('http/middleware_test.dart', http_middleware.main);
  group('http/middleware_tokens_test.dart', http_middleware_tokens.main);
  group('http/multipart_limits_env_test.dart', http_multipart_limits_env.main);
  group(
    'http/multipart_part_headers_test.dart',
    http_multipart_part_headers.main,
  );
  group('http/multipart_socket_test.dart', http_multipart_socket.main);
  group('http/multipart_test.dart', http_multipart.main);
  group('http/outbound_limits_test.dart', http_outbound_limits.main);
  group('http/php_json_encoder_test.dart', http_php_json_encoder.main);
  group('http/php_json_test.dart', http_php_json.main);
  group('http/proxy_guards_test.dart', http_proxy_guards.main);
  group('http/rate_limiter_test.dart', http_rate_limiter.main);
  group(
    'http/request_body_lifecycle_test.dart',
    http_request_body_lifecycle.main,
  );
  group(
    'http/request_hostile_values_test.dart',
    http_request_hostile_values.main,
  );
  group('http/request_id_trust_test.dart', http_request_id_trust.main);
  group('http/request_input_test.dart', http_request_input.main);
  group('http/request_method_body_test.dart', http_request_method_body.main);
  group('http/resources_test.dart', http_resources.main);
  group(
    'http/response_headers_socket_test.dart',
    http_response_headers_socket.main,
  );
  group('http/response_json_bytes_test.dart', http_response_json_bytes.main);
  group(
    'http/response_write_outcome_test.dart',
    http_response_write_outcome.main,
  );
  group(
    'http/server_engine_drain_response_test.dart',
    http_server_engine_drain_response.main,
  );
  group('http/server_engine_test.dart', http_server_engine.main);
  group('http/server_transport_test.dart', http_server_transport.main);
  group('http/shadow_parity_test.dart', http_shadow_parity.main);
  group('http/slow_body_socket_test.dart', http_slow_body_socket.main);
  group('http/static_files_test.dart', http_static_files.main);
  group('http/stream_json_socket_test.dart', http_stream_json_socket.main);
  group('http/streamed_body_scope_test.dart', http_streamed_body_scope.main);
  group('http/throttle_key_bound_test.dart', http_throttle_key_bound.main);
  group('http/unread_body_socket_test.dart', http_unread_body_socket.main);
  group('http/upstream_proxy_test.dart', http_upstream_proxy.main);
  group(
    'conformance/http_conformance_test.dart',
    conformance_http_conformance.main,
  );
  group('security/bearer_token_test.dart', security_bearer_token.main);
  group('security/slash_trimming_test.dart', security_slash_trimming.main);
}

// Runs Daravel's HTTP tests on the native engine (#762): the same files
// as on dart:io, through sockets, with this package's engine registered
// for every application they build.
// What differs is skipped by the tests themselves (`dartIoOnly`, in
// packages/daravel/test/http/support/engine.dart), with the reason the
// deployment guide lists. The files of packages/daravel_session that send
// requests run too: what a browser gets of a session is headers. So do the
// dashboards of Horizon, Pulse and Reverb. Left out:
// the WebSocket and realtime files (core_websocket_suite_test.dart, on the
// backend that serves them), the framing filter in front of dart:io's parser, the HTTP
// client's own files, and those that start a server process of their own
// (native_stop_test.dart and native_swap_test.dart run some). A new file of packages/daravel/test/http that serves
// through a socket goes in here too: it tells whether the transport's side
// of the engine (transport_serving.dart) learned the same.
// ignore_for_file: experimental_member_use
@Timeout(Duration(minutes: 2))
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/src/native_transport.dart';
import 'package:test/test.dart';

import '../../daravel/test/http/answer_headers_wire_test.dart'
    as http_answer_headers_wire;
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
import '../../daravel/test/http/failing_renderer_test.dart'
    as http_failing_renderer;
import '../../daravel/test/http/file_response_test.dart' as http_file_response;
import '../../daravel/test/http/forwarded_headers_socket_test.dart'
    as http_forwarded_headers_socket;
import '../../daravel/test/http/forwarded_port_socket_test.dart'
    as http_forwarded_port_socket;
import '../../daravel/test/http/graceful_drain_test.dart'
    as http_graceful_drain;
import '../../daravel/test/http/graceful_server_socket_test.dart'
    as http_graceful_server_socket;
import '../../daravel/test/http/head_keeps_connection_test.dart'
    as http_head_keeps_connection;
import '../../daravel/test/http/header_bytes_test.dart' as http_header_bytes;
import '../../daravel/test/http/header_limits_socket_test.dart'
    as http_header_limits_socket;
import '../../daravel/test/http/idle_timeout_socket_test.dart'
    as http_idle_timeout_socket;
import '../../daravel/test/http/host_and_length_socket_test.dart'
    as http_host_and_length_socket;
import '../../daravel/test/http/input_vars_limit_test.dart'
    as http_input_vars_limit;
import '../../daravel/test/http/interim_status_socket_test.dart'
    as http_interim_status_socket;
import '../../daravel/test/http/isolate_sizing_test.dart'
    as http_isolate_sizing;
import '../../daravel/test/http/json_api_test.dart' as http_json_api;
import '../../daravel/test/http/json_stream_test.dart' as http_json_stream;
import '../../daravel/test/http/kernel_test.dart' as http_kernel;
import '../../daravel/test/http/late_body_read_socket_test.dart'
    as http_late_body_read_socket;
import '../../daravel/test/http/line_before_handlers_test.dart'
    as http_line_before_handlers;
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
import '../../daravel/test/http/quiet_server_test.dart' as http_quiet_server;
import '../../daravel/test/http/rate_limiter_test.dart' as http_rate_limiter;
import '../../daravel/test/http/refusal_order_test.dart' as http_refusal_order;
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
import '../../daravel/test/http/stop_ends_all_test.dart' as http_stop_ends_all;
import '../../daravel/test/http/stream_json_socket_test.dart'
    as http_stream_json_socket;
import '../../daravel/test/http/streamed_body_scope_test.dart'
    as http_streamed_body_scope;
import '../../daravel/test/http/throttle_key_bound_test.dart'
    as http_throttle_key_bound;
import '../../daravel/test/http/unread_body_socket_test.dart'
    as http_unread_body_socket;
import '../../daravel/test/http/untold_refusals_test.dart'
    as http_untold_refusals;
import '../../daravel/test/http/upstream_proxy_test.dart'
    as http_upstream_proxy;
import '../../daravel/test/http/whole_answers_test.dart' as http_whole_answers;
import '../../daravel/test/http/auto_concurrency_test.dart'
    as http_auto_concurrency;
import '../../daravel/test/http/compress_offload_test.dart'
    as http_compress_offload;
import '../../daravel/test/http/drain_in_flight_test.dart'
    as http_drain_in_flight;
import '../../daravel/test/http/handler_limit_metrics_test.dart'
    as http_handler_limit_metrics;
import '../../daravel/test/http/ingress_copies_test.dart'
    as http_ingress_copies;
import '../../daravel/test/http/live_doctor_shed_test.dart'
    as http_live_doctor_shed;
import '../../daravel/test/http/load_shedding_test.dart' as http_load_shedding;
import '../../daravel/test/http/max_concurrency_test.dart'
    as http_max_concurrency;
import '../../daravel/test/http/request_path_socket_test.dart'
    as http_request_path_socket;
import '../../daravel/test/http/request_peer_test.dart' as http_request_peer;
import '../../daravel/test/http/request_refused_body_events_test.dart'
    as http_request_refused_body_events;
import '../../daravel/test/http/response_pdf_test.dart' as http_response_pdf;
import '../../daravel/test/http/response_reset_slot_test.dart'
    as http_response_reset_slot;
import '../../daravel/test/http/response_write_head_test.dart'
    as http_response_write_head;
import '../../daravel/test/http/route_binding_pipeline_test.dart'
    as http_route_binding_pipeline;
import '../../daravel/test/http/same_origin_test.dart' as http_same_origin;
import '../../daravel/test/http/server_reset_no_uncaught_error_test.dart'
    as http_server_reset_no_uncaught_error;
import '../../daravel/test/http/sse_state_channel_test.dart'
    as http_sse_state_channel;
import '../../daravel/test/http/trust_proxies_hop_ports_test.dart'
    as http_trust_proxies_hop_ports;
import '../../daravel/test/http/trust_proxies_hops_test.dart'
    as http_trust_proxies_hops;
import '../../daravel/test/http/trusted_proxies_config_test.dart'
    as http_trusted_proxies_config;
import '../../daravel/test/http/upload_ole2_mime_test.dart'
    as http_upload_ole2_mime;
import '../../daravel/test/http/cache_unreachable_answer_test.dart'
    as http_cache_unreachable_answer;
import '../../daravel/test/http/pool_exhausted_answer_test.dart'
    as http_pool_exhausted_answer;
import '../../daravel/test/http/singleton_scope_socket_test.dart'
    as http_singleton_scope_socket;
import '../../daravel/test/http/small_chunks_test.dart' as http_small_chunks;
import '../../daravel/test/http/request_timeout_report_test.dart'
    as http_request_timeout_report;
import '../../daravel/test/conformance/http_conformance_test.dart'
    as conformance_http_conformance;
import '../../daravel/test/security/bearer_token_test.dart'
    as security_bearer_token;
import '../../daravel/test/security/slash_trimming_test.dart'
    as security_slash_trimming;
import '../../daravel/test/http/debug_error_page_test.dart'
    as http_debug_error_page;
import '../../daravel/test/http/debug_route_miss_test.dart'
    as http_debug_route_miss;
import '../../daravel/test/http/idempotent_hung_test.dart'
    as http_idempotent_hung;
import '../../daravel/test/http/idempotent_routes_test.dart'
    as http_idempotent_routes;
import '../../daravel/test/http/idempotent_streamed_body_test.dart'
    as http_idempotent_streamed_body;
import '../../daravel/test/http/json_depth_test.dart' as http_json_depth;
import '../../daravel/test/foundation/boot_rollback_test.dart'
    as foundation_boot_rollback;
import '../../daravel/test/security/rate_limit_outage_test.dart'
    as security_rate_limit_outage;
import '../../daravel/test/security/security_test.dart' as security_security;
import '../../daravel_session/test/echo_no_build_test.dart'
    as session_echo_no_build;
import '../../daravel_session/test/garbage_collection_test.dart'
    as session_garbage_collection;
import '../../daravel_session/test/guard_test.dart' as session_guard;
import '../../daravel_session/test/guard_tokens_test.dart'
    as session_guard_tokens;
import '../../daravel_session/test/guest_redirect_test.dart'
    as session_guest_redirect;
import '../../daravel_session/test/guide_examples_test.dart'
    as session_guide_examples;
import '../../daravel_session/test/login_check_count_test.dart'
    as session_login_check_count;
import '../../daravel_session/test/read_only_session_test.dart'
    as session_read_only_session;
import '../../daravel_session/test/session_depth_test.dart'
    as session_session_depth;
import '../../daravel_session/test/session_test.dart' as session_session;
import '../../daravel_session/test/shared_response_test.dart'
    as session_shared_response;
import '../../daravel_session/test/test_client_test.dart'
    as session_test_client;
import '../../daravel_session/test/user_id_outage_test.dart'
    as session_user_id_outage;
import '../../daravel_session/test/validation_redirect_test.dart'
    as session_validation_redirect;
import '../../daravel_session/test/web_routes_test.dart' as session_web_routes;
import '../../daravel_session/test/csrf_except_test.dart'
    as session_csrf_except;
import '../../daravel_session/test/database_gc_refresh_test.dart'
    as session_database_gc_refresh;
import '../../daravel_session/test/database_outage_test.dart'
    as session_database_outage;
import '../../daravel_session/test/error_page_outage_test.dart'
    as session_error_page_outage;
import '../../daravel_session/test/malformed_cookie_test.dart'
    as session_malformed_cookie;
import '../../daravel_session/test/previous_url_test.dart'
    as session_previous_url;
import '../../daravel_session/test/sweep_failure_test.dart'
    as session_sweep_failure;
import '../../daravel_session/test/sweep_transaction_test.dart'
    as session_sweep_transaction;
import '../../daravel_session/test/text_key_remember_test.dart'
    as session_text_key_remember;
import '../../daravel_horizon/test/dashboard_gate_test.dart'
    as horizon_dashboard_gate;
import '../../daravel_horizon/test/maintenance_unknown_test.dart'
    as horizon_maintenance_unknown;
import '../../daravel_horizon/test/routes_test.dart' as horizon_routes;
import '../../daravel_pulse/test/pulse_test.dart' as pulse_pulse;
import '../../daravel_reverb/test/dashboard_test.dart' as reverb_dashboard;
import 'support/backend.dart';

void main() {
  final env = Platform.environment;
  if (env['DARAVEL_ENGINE'] != 'native' ||
      env['DARAVEL_TEST_TRANSPORT'] != 'socket') {
    test(
      "Daravel's HTTP tests on the native engine",
      () {},
      skip:
          'Run with DARAVEL_ENGINE=native DARAVEL_TEST_TRANSPORT=socket (CI '
          'does).',
    );
    return;
  }
  if (backendUnavailable() case final reason?) {
    test("Daravel's HTTP tests on the native engine", () {}, skip: reason);
    return;
  }
  // Every application these files build serves on the engine. Chunked
  // request bodies are let through (HTTP_NATIVE_CHUNKED_BODIES=true) so
  // the files that send them test the engine; native_engine_test.dart
  // tests the default, which refuses them.
  ServerTransport.registerForTests(
    NativeTransport.engineName,
    chunkedTransport,
  );
  group(
    'http/body_default_limit_socket_test.dart',
    http_body_default_limit_socket.main,
  );
  group('http/answer_headers_wire_test.dart', http_answer_headers_wire.main);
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
  group('http/failing_renderer_test.dart', http_failing_renderer.main);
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
  group(
    'http/head_keeps_connection_test.dart',
    http_head_keeps_connection.main,
  );
  group('http/header_bytes_test.dart', http_header_bytes.main);
  group('http/header_limits_socket_test.dart', http_header_limits_socket.main);
  group('http/idle_timeout_socket_test.dart', http_idle_timeout_socket.main);
  group(
    'http/host_and_length_socket_test.dart',
    http_host_and_length_socket.main,
  );
  group('http/input_vars_limit_test.dart', http_input_vars_limit.main);
  group(
    'http/interim_status_socket_test.dart',
    http_interim_status_socket.main,
  );
  group('http/isolate_sizing_test.dart', http_isolate_sizing.main);
  group('http/json_api_test.dart', http_json_api.main);
  group('http/json_stream_test.dart', http_json_stream.main);
  group('http/kernel_test.dart', http_kernel.main);
  group(
    'http/late_body_read_socket_test.dart',
    http_late_body_read_socket.main,
  );
  group('http/line_before_handlers_test.dart', http_line_before_handlers.main);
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
  group('http/quiet_server_test.dart', http_quiet_server.main);
  group('http/rate_limiter_test.dart', http_rate_limiter.main);
  group('http/refusal_order_test.dart', http_refusal_order.main);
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
  group('http/stop_ends_all_test.dart', http_stop_ends_all.main);
  group('http/stream_json_socket_test.dart', http_stream_json_socket.main);
  group('http/streamed_body_scope_test.dart', http_streamed_body_scope.main);
  group('http/throttle_key_bound_test.dart', http_throttle_key_bound.main);
  group('http/unread_body_socket_test.dart', http_unread_body_socket.main);
  group('http/untold_refusals_test.dart', http_untold_refusals.main);
  group('http/upstream_proxy_test.dart', http_upstream_proxy.main);
  group('http/whole_answers_test.dart', http_whole_answers.main);
  group('http/auto_concurrency_test.dart', http_auto_concurrency.main);
  group('http/compress_offload_test.dart', http_compress_offload.main);
  group('http/drain_in_flight_test.dart', http_drain_in_flight.main);
  group(
    'http/handler_limit_metrics_test.dart',
    http_handler_limit_metrics.main,
  );
  group('http/ingress_copies_test.dart', http_ingress_copies.main);
  group('http/live_doctor_shed_test.dart', http_live_doctor_shed.main);
  group('http/load_shedding_test.dart', http_load_shedding.main);
  group('http/max_concurrency_test.dart', http_max_concurrency.main);
  group('http/request_path_socket_test.dart', http_request_path_socket.main);
  group('http/request_peer_test.dart', http_request_peer.main);
  group(
    'http/request_refused_body_events_test.dart',
    http_request_refused_body_events.main,
  );
  group('http/response_pdf_test.dart', http_response_pdf.main);
  group('http/response_reset_slot_test.dart', http_response_reset_slot.main);
  group('http/response_write_head_test.dart', http_response_write_head.main);
  group(
    'http/route_binding_pipeline_test.dart',
    http_route_binding_pipeline.main,
  );
  group('http/same_origin_test.dart', http_same_origin.main);
  group(
    'http/server_reset_no_uncaught_error_test.dart',
    http_server_reset_no_uncaught_error.main,
  );
  group('http/sse_state_channel_test.dart', http_sse_state_channel.main);
  group(
    'http/trust_proxies_hop_ports_test.dart',
    http_trust_proxies_hop_ports.main,
  );
  group('http/trust_proxies_hops_test.dart', http_trust_proxies_hops.main);
  group(
    'http/trusted_proxies_config_test.dart',
    http_trusted_proxies_config.main,
  );
  group('http/upload_ole2_mime_test.dart', http_upload_ole2_mime.main);
  group(
    'http/cache_unreachable_answer_test.dart',
    http_cache_unreachable_answer.main,
  );
  group(
    'http/pool_exhausted_answer_test.dart',
    http_pool_exhausted_answer.main,
  );
  group(
    'http/singleton_scope_socket_test.dart',
    http_singleton_scope_socket.main,
  );
  group('http/small_chunks_test.dart', http_small_chunks.main);
  group(
    'http/request_timeout_report_test.dart',
    http_request_timeout_report.main,
  );
  group(
    'conformance/http_conformance_test.dart',
    conformance_http_conformance.main,
  );
  group('security/bearer_token_test.dart', security_bearer_token.main);
  group('security/slash_trimming_test.dart', security_slash_trimming.main);
  group('http/debug_error_page_test.dart', http_debug_error_page.main);
  group('http/debug_route_miss_test.dart', http_debug_route_miss.main);
  group('http/idempotent_hung_test.dart', http_idempotent_hung.main);
  group('http/idempotent_routes_test.dart', http_idempotent_routes.main);
  group(
    'http/idempotent_streamed_body_test.dart',
    http_idempotent_streamed_body.main,
  );
  group('http/json_depth_test.dart', http_json_depth.main);
  group('foundation/boot_rollback_test.dart', foundation_boot_rollback.main);
  group(
    'security/rate_limit_outage_test.dart',
    security_rate_limit_outage.main,
  );
  group('security/security_test.dart', security_security.main);
  group('session/echo_no_build_test.dart', session_echo_no_build.main);
  group(
    'session/garbage_collection_test.dart',
    session_garbage_collection.main,
  );
  group('session/guard_test.dart', session_guard.main);
  group('session/guard_tokens_test.dart', session_guard_tokens.main);
  group('session/guest_redirect_test.dart', session_guest_redirect.main);
  group('session/guide_examples_test.dart', session_guide_examples.main);
  group('session/login_check_count_test.dart', session_login_check_count.main);
  group('session/read_only_session_test.dart', session_read_only_session.main);
  group('session/session_depth_test.dart', session_session_depth.main);
  group('session/session_test.dart', session_session.main);
  group('session/shared_response_test.dart', session_shared_response.main);
  group('session/test_client_test.dart', session_test_client.main);
  group('session/user_id_outage_test.dart', session_user_id_outage.main);
  group(
    'session/validation_redirect_test.dart',
    session_validation_redirect.main,
  );
  group('session/web_routes_test.dart', session_web_routes.main);
  group('session/csrf_except_test.dart', session_csrf_except.main);
  group(
    'session/database_gc_refresh_test.dart',
    session_database_gc_refresh.main,
  );
  group('session/database_outage_test.dart', session_database_outage.main);
  group('session/error_page_outage_test.dart', session_error_page_outage.main);
  group('session/malformed_cookie_test.dart', session_malformed_cookie.main);
  group('session/previous_url_test.dart', session_previous_url.main);
  group('session/sweep_failure_test.dart', session_sweep_failure.main);
  group('session/sweep_transaction_test.dart', session_sweep_transaction.main);
  group('session/text_key_remember_test.dart', session_text_key_remember.main);
  group('horizon/dashboard_gate_test.dart', horizon_dashboard_gate.main);
  group(
    'horizon/maintenance_unknown_test.dart',
    horizon_maintenance_unknown.main,
  );
  group('horizon/routes_test.dart', horizon_routes.main);
  group('pulse/pulse_test.dart', pulse_pulse.main);
  group('reverb/dashboard_test.dart', reverb_dashboard.main);
}

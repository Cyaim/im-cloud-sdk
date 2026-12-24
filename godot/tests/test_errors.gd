extends "support/connection_test_case.gd"
## Ported from typescript/test/errors.test.ts, in its order.


func _request_answered_with(frame: Dictionary) -> ImCall:
	var call := open_connection().request("group.setRole", {})
	socket().deliver(frame.merged({"id": socket().sent[0].id, "target": "group.setRole"}))
	step()
	return call


func test_maps_status_2_to_1008_unsupported_operation_not_1002_not_found() -> void:
	var call := _request_answered_with({"status": 2, "msg": "endpoint not found"})
	check_error(call, ImErrorCode.UnsupportedOperation)
	check_eq(call.result.error.target, "group.setRole")
	check_eq(call.result.error.message, "endpoint not found")

	# Nulls are omitted on the wire, and the message must name the target regardless.
	call = _request_answered_with({"status": 2})
	check(call.result.error.message.contains("group.setRole"), call.result.error.message)


func test_maps_status_1_to_1000_internal_error_with_the_transport_message() -> void:
	var call := _request_answered_with({"status": 1, "msg": "the endpoint threw"})
	check_error(call, ImErrorCode.InternalError)
	check_eq(call.result.error.message, "the endpoint threw")


func test_carries_trace_id_and_target_onto_a_business_failure() -> void:
	var call := _request_answered_with({"status": 0, "body": {
		"code": 1302, "message": "not friends", "traceId": "trace-9"}})
	check_error(call, 1302)
	check_eq(call.result.error.trace_id, "trace-9")
	check_eq(call.result.error.target, "group.setRole")
	check_eq(call.result.error.is_retryable, false)


func test_fails_an_in_flight_request_1004_not_1005_when_the_socket_drops() -> void:
	var connection := open_connection()
	var call := connection.request("msg.send", {})
	socket().die()
	step()
	check_error(call, ImErrorCode.Timeout)
	check_eq(call.result.error.target, "msg.send")


func test_rejects_a_request_issued_while_offline_instead_of_queueing_it() -> void:
	var connection := new_connection()
	check_error(connection.request("msg.send", {}), ImErrorCode.ServiceUnavailable)
	connection.open()
	accept()
	check_eq(socket().sent.size(), 0, "the refused request was sent later")


func test_classification_matches_the_table_in_contract_7_3_exactly() -> void:
	var retryable := [1000, 1003, 1004, 1005]
	var reauth := [1100, 1101, 1102]
	var held := [1100, 1101, 1102, 1201, 2101, 2102]

	# Every code there is, so nothing outside the three lists can be classified by accident.
	var codes: Array = ImErrorCode.new().get_script().get_script_constant_map().values()
	check(codes.size() > 70, "the error table has shrunk")
	for code: int in codes:
		var error := ImError.new(code, "x")
		check_eq(error.is_retryable, retryable.has(code), "%d is_retryable" % code)
		check_eq(error.requires_reauth, reauth.has(code), "%d requires_reauth" % code)
		check_eq(ImError.is_held_for_repair_code(code), held.has(code), "%d held" % code)


# ----------------------------------------------------------------- cancellation

func _cancellable() -> ImRequestOptions:
	var request_options := ImRequestOptions.new()
	request_options.cancel_token = ImCancelToken.new()
	return request_options


func test_cancelling_is_not_an_error_and_removes_the_pending_entry() -> void:
	var connection := open_connection()
	var request_options := _cancellable()
	var call := connection.request("msg.send", {}, request_options)
	check_eq(connection.get_pending_count(), 1)

	request_options.cancel_token.cancel()
	check(call.is_done(), "did not settle")
	check_eq(call.result.cancelled, true)
	check_eq(call.result.ok, false)
	check(call.result.error == null, "a cancellation carries no ImError")
	check_eq(connection.get_pending_count(), 0)

	# The late reply finds nobody and disturbs nothing.
	socket().reply_latest("msg.send", null)
	step()
	check_eq(connection.get_state(), State.OPEN)


func test_settles_immediately_when_the_token_is_already_cancelled() -> void:
	var connection := open_connection()
	var request_options := _cancellable()
	request_options.cancel_token.cancel()
	var call := connection.request("msg.send", {}, request_options)
	check(call.is_done() and call.result.cancelled, "was not cancelled")
	check_eq(socket().sent.size(), 0)


func test_leaves_nothing_pending_after_an_ordinary_reply() -> void:
	var connection := open_connection()
	var request_options := _cancellable()
	var call := connection.request("conv.unreadTotal", {}, request_options)
	socket().reply_latest("conv.unreadTotal", 3)
	step()
	check_eq(call.result.data, 3)
	check_eq(connection.get_pending_count(), 0)
	check_eq(request_options.cancel_token.cancelled.get_connections().size(), 0, "still listening")
	request_options.cancel_token.cancel()
	check_eq(call.result.ok, true)


# --------------------------------------------------- token expiry on a live socket

func test_reauths_on_the_existing_socket_and_retries_the_failed_requests_once() -> void:
	var refreshes := [0]
	var with := options()
	with.on_token_expired = func() -> String:
		refreshes[0] += 1
		return "token-2"
	var connection := open_connection(with)

	# Two at once: they must share one refresh.
	var calls: Array[ImCall] = [connection.request("conv.list", {}), connection.request("conv.list", {})]
	for request in socket().requests_to("conv.list"):
		socket().reply(request, null, 1101, {"message": "token expired"})
	step()
	check_eq(socket().requests_to("conn.reauth").size(), 1)
	check_eq(socket().requests_to("conn.reauth")[0].body, {"token": "token-2"})

	socket().reply_latest("conn.reauth", null)
	step()
	var requests := socket().requests_to("conv.list")
	check_eq(requests.size(), 4)
	socket().reply(requests[2], {"ok": true})
	socket().reply(requests[3], null, 1101)
	step()

	check_eq(calls[0].result.data, {"ok": true})
	check_error(calls[1], 1101, "a second 1101 is final")
	check_eq(refreshes, [1])
	check_eq(connection.get_current_token(), "token-2")
	check_eq(sockets.size(), 1, "the socket must not have been replaced")


func test_surfaces_1101_with_requires_reauth_when_the_host_app_has_no_fresh_token() -> void:
	var with := options()
	with.on_token_expired = func() -> String: return ""
	var call := open_connection(with).request("conv.list", {})
	socket().reply(socket().sent[0], null, 1101, {"message": "token expired"})
	step()
	check_error(call, 1101)
	check_eq(call.result.error.requires_reauth, true)
	check_eq(call.result.error.target, "conv.list")


# ------------------------------------------------------------ feature flags, kicks

func test_does_not_latch_1203_feature_not_enabled_locally() -> void:
	var client := open_client()
	for attempt in 2:
		var call := client.start("msg.typing", {"conversationId": "c1", "typing": true})
		socket().reply(socket().requests_to("msg.typing").back(), null, 1203)
		step()
		check_error(call, 1203)
	check_eq(socket().requests_to("msg.typing").size(), 2, "both calls must reach the wire")


func test_stops_reconnecting_after_a_kick() -> void:
	var client := open_client()
	var kicks := []
	client.kicked.connect(kicks.append)

	# The server announces the kick, then closes. The application hears of it once.
	socket().push("conn.kick", {"reason": "MultiLoginPolicy"})
	socket().die("im-kick:MultiLoginPolicy")
	step()
	check_eq(client.get_state(), State.CLOSED)
	check_eq(kicks, ["MultiLoginPolicy"])
	step(60000)
	check_eq(sockets.size(), 1)

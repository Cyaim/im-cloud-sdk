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


## The two layers are never merged: a call that was not delivered has no business outcome to read.
func test_a_non_zero_status_never_reads_the_business_code() -> void:
	var body := {"code": 1302, "message": "not friends", "traceId": "trace-9", "data": {"x": 1}}
	for expected: Array in [[1, 1000], [2, 1008], [3, 1000]]:
		var call := _request_answered_with({"status": expected[0], "body": body})
		check_error(call, expected[1], "status %d" % expected[0])
		check_eq(call.result.error.trace_id, "trace-9")
	var success := _request_answered_with({"status": 1, "body": {"code": 0}})
	check_error(success, 1000, "status 1 with code 0")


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
	check_eq(request_options.cancel_token._callbacks.size(), 0, "still listening")
	request_options.cancel_token.cancel()
	check_eq(call.result.ok, true)


func test_one_token_cancels_every_request_it_was_passed_to() -> void:
	var connection := open_connection()
	var request_options := _cancellable()
	var calls: Array[ImCall] = []
	for i in 3:
		calls.append(connection.request("msg.send", {}, request_options))
	var other := connection.request("msg.send")

	request_options.cancel_token.cancel()
	for call in calls:
		check(call.is_done() and call.result.cancelled, "was not cancelled")
	check(not other.is_done(), "cancelled a request without the token")
	check_eq(connection.get_pending_count(), 1)


func test_disconnecting_as_the_first_cancelled_request_resumes_leaves_the_rest_cancelled() -> void:
	var connection := open_connection()
	var request_options := _cancellable()
	var use := func() -> void:
		await connection.request("msg.send", {}, request_options).wait()
		connection.close()
	use.call()
	var second := connection.request("msg.send", {}, request_options)

	request_options.cancel_token.cancel()
	check(second.is_done() and second.result.cancelled, "the second was not cancelled")
	check_eq(connection.get_pending_count(), 0)
	check_eq(connection.get_state(), State.CLOSED)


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


## Found against a real server: the call answered 0, and the next handshake was refused with the old token.
func test_a_token_given_to_conn_reauth_by_hand_is_the_one_the_next_connection_uses() -> void:
	var connection := open_connection()
	connection.request("conn.reauth", {"token": "refused"})
	socket().reply(socket().requests_to("conn.reauth").back(), null, 1101)
	step()
	check_eq(connection.get_current_token(), "token-1", "a refused token was kept")

	connection.request("conn.reauth", {"token": "token-2"})
	socket().reply_latest("conn.reauth", null)
	step()
	socket().die()
	step()
	accept()
	check_eq(socket().query().token, "token-2")


func test_surfaces_1101_with_requires_reauth_when_the_host_app_has_no_fresh_token() -> void:
	var with := options()
	with.on_token_expired = func() -> String: return ""
	var call := open_connection(with).request("conv.list", {})
	socket().reply(socket().sent[0], null, 1101, {"message": "token expired"})
	step()
	check_error(call, 1101)
	check_eq(call.result.error.requires_reauth, true)
	check_eq(call.result.error.target, "conv.list")


# ------------------------------------------------ while the application fetches a token

## Its coroutine dies with it, as a scene's does when the game changes scene.
class TokenSource extends Node:
	signal answered(token: String)
	var asked := 0

	func fetch() -> String:
		asked += 1
		return await answered


## A client whose request was just answered 1101 and which is now waiting for `source`.
func _expired(with: ImClientOptions, source: TokenSource, request_options: ImRequestOptions = null) -> ImCall:
	with.on_token_expired = source.fetch
	var client := open_client(with)
	return _answer_1101(client, request_options)


func _answer_1101(client: ImClient, request_options: ImRequestOptions = null) -> ImCall:
	var call := client.start("group.info", {}, request_options)
	socket().reply(socket().requests_to("group.info").back(), null, 1101, {"message": "token expired"})
	step()
	return call


func test_disconnecting_during_a_token_fetch_settles_the_request_with_its_1101() -> void:
	var source := TokenSource.new()
	var with := options()
	var call := _expired(with, source)
	check(not call.is_done(), "did not wait for the token")
	_subject.disconnect_from_server()
	check_error(call, 1101)

	# The next session asks again, and the answer to the old question is not taken for the new one.
	_subject.connect_to_server()
	accept()
	var next := TokenSource.new()
	with.on_token_expired = next.fetch
	call = _answer_1101(_subject)
	source.answered.emit("stale")
	check_eq(socket().requests_to("conn.reauth").size(), 0, "used a token fetched for the old session")
	next.answered.emit("token-2")
	check_eq(socket().requests_to("conn.reauth").back().body, {"token": "token-2"})
	check(not call.is_done(), "settled before the reauth")
	source.free()
	next.free()


func test_freeing_the_client_during_a_token_fetch_settles_the_request() -> void:
	var source := TokenSource.new()
	var call := _expired(options(), source)
	_subject.free()
	_subject = null
	check_error(call, 1101)
	source.answered.emit("late")
	source.free()


func test_a_token_source_that_never_answers_is_given_up_on() -> void:
	var source := TokenSource.new()
	var with := options()
	var call := _expired(with, source)
	source.free()
	step(199)
	check(not call.is_done(), "gave up early")
	step(1)
	check_error(call, 1101)

	# On the same connection, with a source that works.
	with.on_token_expired = func() -> String: return "token-2"
	call = _answer_1101(_subject)
	socket().reply_latest("conn.reauth", null)
	step()
	socket().reply_latest("group.info", {"ok": true})
	step()
	check(call.is_done() and call.result.ok, "a later 1101 was not repaired")


func test_a_new_token_source_works_after_a_reconnect() -> void:
	var source := TokenSource.new()
	var with := options()
	var first := _expired(with, source)
	source.free()
	_subject.disconnect_from_server()
	check_error(first, 1101)

	with.on_token_expired = func() -> String: return "token-2"
	_subject.connect_to_server()
	accept()
	var call := _answer_1101(_subject)
	socket().reply_latest("conn.reauth", null)
	step()
	socket().reply_latest("group.info", {"ok": true})
	step()
	check(call.is_done() and call.result.ok, "the 1101 was not repaired")


func test_cancelling_during_a_token_fetch_settles_that_request_only() -> void:
	var source := TokenSource.new()
	var request_options := _cancellable()
	var cancelled := _expired(options(), source, request_options)
	var other := _answer_1101(_subject)
	request_options.cancel_token.cancel()
	check(cancelled.is_done() and cancelled.result.cancelled, "was not cancelled")
	check(not other.is_done(), "cancelled the other request")
	check_eq(source.asked, 1)

	source.answered.emit("token-2")
	socket().reply_latest("conn.reauth", null)
	step()
	check_eq(socket().requests_to("group.info").size(), 3, "only the other request is sent again")
	source.free()


func test_a_reconnect_whose_token_source_never_answers_closes() -> void:
	var source := TokenSource.new()
	var with := options()
	with.on_token_expired = source.fetch
	var opening := new_connection(with).open()
	socket().die("im-kick:TokenExpired")
	step()
	source.free()
	step(199)
	check(not opening.is_done(), "gave up early")
	step(1)
	check_error(opening, 1101)
	check_eq(_subject.get_state(), State.CLOSED)
	check_eq(_subject.get_timers().pending_count(), 0)


func test_an_answer_in_time_leaves_no_timer_behind() -> void:
	var source := TokenSource.new()
	var with := options()
	with.on_token_expired = source.fetch
	var connection := open_connection(with)
	socket().die("im-kick:TokenExpired")
	step()
	step(150)
	source.answered.emit("token-2")
	step()
	accept()
	step(100)
	check_eq(connection.get_state(), State.OPEN)
	check_eq(connection.get_current_token(), "token-2")
	check_eq(connection.get_timers().pending_count(), 1, "only the heartbeat")
	source.free()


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

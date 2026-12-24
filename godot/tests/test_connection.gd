extends "support/connection_test_case.gd"
## Ported from typescript/test/connection.test.ts, in its order. The tests after the marker near the
## end cover what WebSocketPeer and polling add, and have no TypeScript counterpart.


func test_puts_the_handshake_credentials_in_the_query_string() -> void:
	var with := options()
	with.client_version = "1.2.3"
	with.language = "zh-CN"
	with.token = "a+b/c=&d"
	open_connection(with)

	check(socket().url.begins_with("wss://im.test/im?"), socket().url)
	check_eq(socket().query(), {
		"appId": "demo", "token": "a+b/c=&d", "deviceId": "device-1", "platform": "5", "v": "1",
		"cv": "1.2.3", "lang": "zh-CN",
	})


func test_reports_its_own_version_as_cv_when_the_application_does_not_set_one() -> void:
	open_connection()
	check_eq(socket().query().cv, "im-godot/" + ImSdk.PACKAGE_VERSION)


func test_rejects_a_request_issued_while_offline_instead_of_queueing_it() -> void:
	var connection := new_connection()
	check_error(connection.request("msg.send", {}), 1005)


func test_turns_a_non_zero_business_code_into_an_error_carrying_the_trace_id() -> void:
	var connection := open_connection()
	var call := connection.request("msg.send", {})
	socket().reply(socket().requests_to("msg.send")[0], null, 1302,
			{"message": "not friends", "traceId": "trace-9"})
	step()

	check_error(call, 1302)
	check_eq(call.result.error.message, "not friends")
	check_eq(call.result.error.trace_id, "trace-9")
	check_eq(call.result.error.target, "msg.send")


func test_rejects_in_flight_requests_when_the_socket_dies_rather_than_leaving_them_hanging() -> void:
	var connection := open_connection()
	var call := connection.request("msg.send", {})
	socket().die()
	step()
	check_error(call, 1004)


func test_times_out_a_request_the_server_never_answers() -> void:
	var connection := open_connection()
	var call := connection.request("msg.send", {})
	step(199)
	check(not call.is_done(), "timed out early")
	step(1)
	check_error(call, 1004)


func test_multiplexes_a_reply_finds_the_caller_waiting_for_it() -> void:
	var connection := open_connection()
	var first := connection.request("conv.list", {"page": 1})
	var second := connection.request("conv.list", {"page": 2})
	var requests := socket().requests_to("conv.list")

	# Out of order on purpose: the id is all that correlates them.
	socket().reply(requests[1], {"n": 2})
	socket().reply(requests[0], {"n": 1})
	step()

	check_eq(first.result.data, {"n": 1})
	check_eq(second.result.data, {"n": 2})


# ---------------------------------------------------------------- kick handling

func test_stops_reconnecting_after_a_terminal_kick() -> void:
	for reason: String in ["MultiLoginPolicy", "TokenRevoked", "UserBanned", "AppDisabled", "AdminKick"]:
		sockets.clear()
		var connection := open_connection()
		var kicks := []
		connection.on("conn.kick", func(frame: Dictionary) -> void: kicks.append(frame.body.data.reason))

		socket().die("im-kick:" + reason)
		step()
		check_eq(connection.get_state(), State.CLOSED, reason)
		check_eq(kicks, [reason])

		step(60000)
		check_eq(sockets.size(), 1, reason)


func test_reconnects_after_an_ordinary_network_death() -> void:
	var connection := open_connection()
	socket().die()
	step()
	step()
	check_eq(sockets.size(), 2)
	check_eq(connection.get_state(), State.RECONNECTING)


func test_refreshes_the_token_before_reconnecting_when_it_expired() -> void:
	var refreshes := [0]
	var with := options()
	with.on_token_expired = func() -> String:
		refreshes[0] += 1
		return "token-2"
	var connection := open_connection(with)

	socket().die("im-kick:TokenExpired")
	step()
	step()
	check_eq(sockets.size(), 2)
	check_eq(refreshes, [1])
	check_eq(socket().query().token, "token-2")
	check_eq(connection.get_state(), State.RECONNECTING)


func test_closes_instead_of_looping_when_the_host_app_refuses_a_fresh_token() -> void:
	# A provider written with no return type can answer null as well as "".
	for refusal: Variant in ["", null]:
		sockets.clear()
		var with := options()
		with.on_token_expired = func() -> Variant: return refusal
		var connection := open_connection(with)

		socket().die("im-kick:TokenExpired")
		step()
		check_eq(connection.get_state(), State.CLOSED)
		step(60000)
		check_eq(sockets.size(), 1)


# ------------------------------------------- open() settles once the connection is open

func test_open_does_not_settle_before_the_socket_opens() -> void:
	var connection := new_connection()
	var opening := connection.open()
	step(20)
	check(not opening.is_done(), "settled while the socket was still connecting")

	accept()
	check(opening.is_done() and opening.result.ok, "did not settle")
	check_eq(connection.get_state(), State.OPEN)


func test_a_request_made_straight_after_open_goes_out() -> void:
	var connection := new_connection()
	var outcome := []
	var use := func() -> void:
		await connection.open().wait()
		outcome.append(await connection.request("conn.heartbeat").wait())
	use.call()
	accept()

	check_eq(socket().sent.size(), 1)
	check_eq(socket().sent[0].target, "conn.heartbeat")
	socket().reply_latest("conn.heartbeat", {"heartbeat": 30})
	step()
	check(outcome.size() == 1 and outcome[0].ok, "the request did not succeed")


func test_open_waits_out_a_failed_first_attempt_and_settles_on_the_reconnect() -> void:
	var connection := new_connection()
	var opening := connection.open()
	socket().die()
	step()
	step()
	check_eq(sockets.size(), 2)
	check(not opening.is_done(), "a gateway mid-restart must be waited out")

	accept()
	check(opening.is_done() and opening.result.ok, "did not settle on the reconnect")


func test_a_second_open_while_connecting_waits_for_the_same_socket() -> void:
	var connection := new_connection()
	var first := connection.open()
	var second := connection.open()
	accept()
	check(first.is_done() and first.result.ok, "first")
	check(second.is_done() and second.result.ok, "second")
	check_eq(sockets.size(), 1)


func test_open_fails_when_a_terminal_kick_closes_the_socket_first() -> void:
	var opening := new_connection().open()
	socket().die("im-kick:UserBanned")
	step()
	check_error(opening, 1100)
	check(opening.result.error.message.contains("UserBanned"), opening.result.error.message)


func test_open_fails_with_1101_when_the_token_expired_and_there_is_no_fresh_one() -> void:
	var opening := new_connection().open()
	socket().die("im-kick:TokenExpired")
	step()
	check_error(opening, 1101)


## TypeScript: "rejects, and stays connectable, when there is no WebSocket implementation". Here the
## equivalent is an endpoint WebSocketPeer refuses to dial.
func test_open_fails_and_stays_usable_when_the_attempt_cannot_begin() -> void:
	connect_error = ERR_INVALID_PARAMETER
	var connection := new_connection()
	var opening := connection.open()
	check_error(opening, 1001)
	check(opening.result.error.message.contains("wss://im.test"), opening.result.error.message)

	connect_error = OK
	opening = connection.open()
	accept()
	check(opening.is_done() and opening.result.ok, "a later open() did not work")


func test_open_fails_when_close_is_called_before_the_socket_opens() -> void:
	var connection := new_connection()
	var opening := connection.open()
	connection.close()
	check_error(opening, 1100)


func test_reconnects_on_an_unrecognised_kick_reason() -> void:
	var connection := open_connection()
	socket().die("im-kick:SomethingNewInV2")
	step()
	step()
	check_eq(sockets.size(), 2)
	check_eq(connection.get_state(), State.RECONNECTING)


# --------------------------------------------------- no TypeScript counterpart below

func test_reconnect_delay_follows_the_backoff_and_resets_once_open() -> void:
	var with := options()
	with.random = func() -> float: return 1.0
	open_connection(with)

	for ceiling: int in [1000, 2000, 4000, 8000, 16000, 30000, 30000]:
		var before := sockets.size()
		socket().die()
		step()
		step(ceiling - 1)
		check_eq(sockets.size(), before, "reconnected before %d ms" % ceiling)
		step(1)
		check_eq(sockets.size(), before + 1, "did not reconnect at %d ms" % ceiling)

	accept()
	socket().die()
	step()
	var count := sockets.size()
	step(1000)
	check_eq(sockets.size(), count + 1, "a successful open did not reset the attempt count")


func test_an_attempt_that_never_opens_is_abandoned_and_retried() -> void:
	var opening := new_connection().open()
	step(29999)
	check_eq(sockets.size(), 1)
	step(1)
	check_eq(sockets[0].closed_with, [4000, "connect-timeout"])
	step()
	check_eq(sockets.size(), 2)
	check(not opening.is_done(), "a slow attempt is waited out")

	accept()
	check(opening.result.ok, "did not settle")
	step(29999)
	check_eq(sockets.size(), 2, "the connect timer outlived the attempt")


func test_close_wins_over_a_token_refresh_in_progress() -> void:
	var provider := ImCall.new()
	var with := options()
	with.on_token_expired = func() -> String:
		await provider.completed
		return "token-2"
	var connection := open_connection(with)

	socket().die("im-kick:TokenExpired")
	step()
	check_error(connection.request("msg.send"), 1005, "a request while the token is fetched")
	connection.close()
	provider.completed.emit(null)
	step(60000)
	check_eq(connection.get_state(), State.CLOSED)
	check_eq(sockets.size(), 1, "reopened after close()")


func test_close_sends_the_close_frame_and_is_idempotent() -> void:
	var connection := open_connection()
	var states := []
	connection.state_changed.connect(states.append)
	var call := connection.request("msg.send")
	connection.close()
	connection.close()
	check_error(call, 1004)
	check_eq(states, [State.CLOSED])
	check_eq(sockets[0].closed_with, [1000, "client-close"])

	# Polled for a while so that the close frame can leave, then let go.
	var polls := sockets[0].poll_count
	step()
	check_eq(sockets[0].poll_count, polls + 1)
	step(2000)
	polls = sockets[0].poll_count
	step()
	check_eq(sockets[0].poll_count, polls)


func test_close_from_inside_a_listener_is_safe() -> void:
	var connection := new_connection()
	connection.state_changed.connect(func(state: int) -> void:
		if state == State.OPEN:
			connection.close())
	var opening := connection.open()
	accept()
	check_error(opening, 1100)
	check_eq(connection.get_state(), State.CLOSED)
	step(60000)
	check_eq(sockets.size(), 1)
	check_eq(sockets[0].sent.size(), 0, "a heartbeat outlived the connection")


func test_a_caller_that_resumes_on_a_lost_connection_sees_it_as_lost() -> void:
	var connection := open_connection()
	var seen := []
	var use := func() -> void:
		await connection.request("msg.send").wait()
		seen.append(connection.get_state())
		seen.append((await connection.request("msg.send").wait()).error.code)
	use.call()
	socket().die()
	step()
	check_eq(seen, [State.RECONNECTING, 1005])


func test_beats_at_the_servers_interval() -> void:
	open_connection()
	step(29999)
	check_eq(socket().requests_to("conn.heartbeat").size(), 0)
	step(1)
	check_eq(socket().requests_to("conn.heartbeat").size(), 1)
	socket().reply_latest("conn.heartbeat", {"serverTime": 1, "intervalSeconds": 10})
	step()

	step(9999)
	check_eq(socket().requests_to("conn.heartbeat").size(), 1)
	step(1)
	check_eq(socket().requests_to("conn.heartbeat").size(), 2)


func test_a_missed_heartbeat_replaces_the_socket_without_waiting_for_the_peer() -> void:
	var connection := open_connection()
	var states := []
	connection.state_changed.connect(states.append)
	step(30000)
	step(200)
	check_eq(sockets[0].closed_with, [4000, "heartbeat-failed"])
	check_eq(states, [State.RECONNECTING])
	step()
	check_eq(sockets.size(), 2)


func test_a_heartbeat_lost_with_its_socket_is_not_a_second_failure() -> void:
	var with := options()
	with.random = func() -> float: return 1.0
	var connection := open_connection(with)
	step(30000)
	socket().die()
	step()
	# Counted twice, the first retry would draw from the second attempt's ceiling, 2000.
	step(1000)
	check_eq(sockets.size(), 2)

	accept()
	step(30000)
	check_eq(socket().requests_to("conn.heartbeat").size(), 1)
	connection.close()
	step(60000)
	check_eq(connection.get_state(), State.CLOSED)
	check_eq(sockets.size(), 2, "a heartbeat failed by close() reopened the connection")


func test_a_reply_that_arrived_during_a_long_frame_beats_its_own_timeout() -> void:
	var connection := open_connection()
	var call := connection.request("msg.send")
	socket().reply_latest("msg.send", null)
	step(5000)
	check(call.is_done() and call.result.ok, "timed out a request that had been answered")


func test_frames_that_arrive_with_the_close_are_still_delivered() -> void:
	var connection := open_connection()
	var call := connection.request("msg.send")
	var seen := []
	connection.on("evt.message", func(_frame: Dictionary) -> void: seen.append(connection.get_state()))
	socket().reply_latest("msg.send", null)
	socket().push("evt.message", {})
	socket().die()
	step()
	check(call.result.ok, "the reply was lost")
	check_eq(seen, [State.OPEN])


func test_ignores_what_is_not_a_frame() -> void:
	var connection := open_connection()
	var seen := []
	connection.on("evt.read", seen.append)
	for text: String in ["", "{", "[]", "7", "{}", '{"id":5,"target":null}', '{"target":"evt.unknown"}']:
		socket().deliver_text(text)
	socket().push("evt.read", null)
	step()
	check_eq(seen.size(), 1)
	check_eq(connection.get_state(), State.OPEN)


func test_a_listener_can_unsubscribe_itself_or_another_while_being_called() -> void:
	var connection := open_connection()
	var seen := []
	var offs := {}
	offs.a = connection.on("evt.read", func(_frame: Dictionary) -> void:
		seen.append("a")
		offs.a.call()
		offs.b.call())
	offs.b = connection.on("evt.read", func(_frame: Dictionary) -> void: seen.append("b"))
	connection.on("evt.read", func(_frame: Dictionary) -> void: seen.append("c"))
	socket().push("evt.read", {})
	socket().push("evt.read", {})
	step()
	check_eq(seen, ["a", "c", "c"])
	offs.clear()


func test_a_frame_the_socket_refuses_fails_the_request_and_leaves_nothing_pending() -> void:
	var connection := open_connection()
	socket().send_error = ERR_OUT_OF_MEMORY
	check_error(connection.request("msg.send"), 1005)
	check_eq(connection.get_pending_count(), 0)

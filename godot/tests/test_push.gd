extends "support/api_test_case.gd"
## Ported from typescript/test/push.test.ts: push registration (CONTRACT §6.2) and reporting a tap. One test
## there, one here; the ones about a token replaced during a registration have no TypeScript counterpart.


## A client that was given its token before it first connected.
func open_with_token(provider := "fcm", token := "vendor-token-1") -> void:
	create(options())
	check(settled(begin(client.push.set_token, [provider, token]), "set_token") == null, "a payload")
	check_eq(sockets.size(), 0, "sockets opened by set_token")
	client.connect_to_server()
	accept()


## Answers what the client sends on every connect.
func settle_connect() -> void:
	answer("push.register")
	answer_run()


func push_warnings() -> int:
	return Array(engine_log.take_warnings()) \
			.filter(func(line: String) -> bool: return "push token" in line).size()


## The lines clicked() leaves in the SDK's log.
func click_lines() -> Array:
	return (await client.log.read()) \
			.filter(func(line: Dictionary) -> bool: return "push.clicked" in line.msg) \
			.map(func(line: Dictionary) -> String: return line.level)


func test_registers_on_every_connect_not_once_at_install() -> void:
	open_with_token()
	settle_connect()
	for i in 2:
		reconnect()
		check(not requests("push.register").is_empty(), "nothing registered on reconnect %d" % i)
		settle_connect()
	var count := 0
	for each in sockets:
		count += each.requests_to("push.register").size()
	check_eq([sockets.size(), count], [3, 3])
	check(client.push.is_registered(), "registered")


func test_never_puts_an_identity_in_the_body() -> void:
	open_with_token("apns", "apns-token")
	check_eq(body("push.register"), {"provider": "apns", "token": "apns-token"})


func test_sends_a_token_that_arrived_while_offline_on_the_next_connect() -> void:
	open()
	check_eq(requests("push.register").size(), 0, "registered without a token")
	socket().die()
	step()
	check_eq(sockets.size(), 2)
	settled(begin(client.push.set_token, ["fcm", "late-token"]), "set_token")
	check_eq(requests("push.register").size(), 0, "sent before the socket opened")
	accept()
	check_eq(requests("push.register").size(), 1)
	check_eq(body("push.register").token, "late-token")


func test_registers_a_refreshed_token_at_once_when_the_socket_is_up() -> void:
	open_with_token()
	settle_connect()
	var pending := begin(client.push.set_token, ["fcm", "vendor-token-2"])
	check_eq(requests("push.register").size(), 2)
	check_eq(body("push.register").token, "vendor-token-2")
	check_eq([client.push.is_registered(), client.push.get_current_token()], [false, "vendor-token-2"])
	answer("push.register")
	settled(pending, "set_token")
	check(client.push.is_registered(), "registered")


func test_unregisters_before_the_socket_closes_on_logout() -> void:
	open_with_token()
	settle_connect()
	client.logout()
	check_eq(requests("push.unregister").size(), 1)
	check_eq(socket().closed_with, [], "closed before the server answered")
	check_eq(client.get_state(), State.OPEN)
	answer("push.unregister")
	check(not socket().closed_with.is_empty(), "still open after the answer")
	check_eq(socket().sent.back().target, "push.unregister", "the last frame")
	check_eq(client.get_state(), State.CLOSED)
	check_eq([client.push.get_current_token(), client.push.is_registered()], ["", false])


func test_does_not_unregister_on_an_ordinary_disconnect() -> void:
	open_with_token()
	settle_connect()
	client.disconnect_from_server()
	step()
	check_eq(requests("push.unregister").size(), 0)
	check_eq(client.push.get_current_token(), "vendor-token-1", "kept for the next connect")


func test_warns_once_when_a_held_token_never_registered() -> void:
	open_with_token()
	check_eq(push_warnings(), 0)
	refuse("push.register", 1203, "offline push is disabled for this app")
	check_eq(push_warnings(), 1)
	check(not client.push.is_registered(), "registered")
	reconnect()
	refuse("push.register", 1203, "still disabled")
	step(60)
	check_eq(push_warnings(), 0, "a warning on every connect")


func test_reports_the_tap_with_what_the_payload_gave_it_and_no_identity() -> void:
	open()
	var pending := begin(client.push.clicked, [{"messageId": "350598345233801216"}])
	check_eq(body("push.clicked"), {"messageId": "350598345233801216"})
	check(raw("push.clicked").contains('"messageId":"350598345233801216"'), raw("push.clicked"))
	answer("push.clicked")
	check_eq(settled(pending), null)
	check_eq(await click_lines(), [], "a line about a report that worked")


func test_a_tap_without_a_delivery_row_is_no_failure_and_not_retried() -> void:
	open()
	var pending := begin(client.push.clicked, [{"pushId": "pu_gone"}])
	refuse("push.clicked", ImErrorCode.PushDeliveryNotFound, "no delivery record")
	check_eq(settled(pending), null)
	step(1000)
	check_eq(requests("push.clicked").size(), 1)
	check_eq(await click_lines(), ["debug"])


func test_a_tap_while_the_socket_is_down_is_no_failure() -> void:
	open()
	client.disconnect_from_server()
	check_eq(settled(begin(client.push.clicked, [{"messageId": "350598345233801216"}])), null)
	check_eq(await click_lines(), ["debug"])


func test_cancelling_a_report_still_shows() -> void:
	open()
	var with := ImRequestOptions.new()
	with.cancel_token = ImCancelToken.new()
	var pending := begin(client.push.clicked, [{"messageId": "350598345233801216"}, with])
	with.cancel_token.cancel()
	var result := pending.result
	check(result != null and result.cancelled and not result.ok and result.error == null, "not cancelled")


# ------------------------------------------------------- not in the TypeScript file

func test_an_older_registration_does_not_bring_its_token_back() -> void:
	open_with_token()
	begin(client.push.set_token, ["fcm", "vendor-token-2"])
	var sent := socket().requests_to("push.register")
	check_eq(sent.size(), 2)
	socket().reply(sent[0], null)
	step()
	check_eq([client.push.get_current_token(), client.push.is_registered()], ["vendor-token-2", false])
	socket().reply(sent[1], null, 1000)
	step()
	reconnect()
	check_eq(body("push.register").token, "vendor-token-2", "the next connect registers the newest token")


## Two direct registrations under way. The last one made is the current token, whatever the order of the
## answers; when it failed, the next connect tries it again, and the earlier one does not come back.
func test_the_last_of_two_registrations_wins_in_every_order() -> void:
	for case: Array in [
		# [answers in order as [which, code], registered at the end]
		[[[0, 0], [1, 0]], true],
		[[[1, 0], [0, 0]], true],
		[[[0, 0], [1, 1000]], false],
		[[[1, 1000], [0, 0]], false],
		[[[0, 1000], [1, 0]], true],
		[[[1, 0], [0, 1000]], true],
		[[[0, 1000], [1, 1000]], false],
	]:
		open()
		for token: String in ["A", "B"]:
			begin(client.push.register, [{"provider": "fcm", "token": token}])
		var sent := socket().requests_to("push.register")
		for reply: Array in case[0]:
			socket().reply(sent[reply[0]], null, reply[1])
			step()
		check_eq([client.push.get_current_token(), client.push.is_registered()], ["B", case[1]], str(case[0]))
		reconnect()
		check_eq(body("push.register").token, "B", "registered on reconnect after %s" % [case[0]])
		client.disconnect_from_server()


func test_clearing_the_token_outlasts_a_registration_under_way() -> void:
	open()
	begin(client.push.register, [{"provider": "fcm", "token": "A"}])
	client.push.clear_token()
	answer("push.register")
	check_eq([client.push.get_current_token(), client.push.is_registered()], ["", false])
	reconnect()
	check_eq(requests("push.register").size(), 0)


func test_a_late_unregister_answer_does_not_undo_a_newer_registration() -> void:
	open_with_token()
	settle_connect()
	begin(client.push.unregister)
	begin(client.push.set_token, ["fcm", "vendor-token-2"])
	answer("push.register")
	answer("push.unregister")
	check(client.push.is_registered(), "registered")


func test_a_refused_reconnect_registration_is_not_registered_any_more() -> void:
	open_with_token()
	settle_connect()
	check(client.push.is_registered(), "registered")
	reconnect()
	refuse("push.register", 1000)
	check(not client.push.is_registered(), "still registered")


func test_a_registration_refused_late_does_not_undo_a_newer_one() -> void:
	open_with_token()
	begin(client.push.set_token, ["fcm", "vendor-token-2"])
	var sent := socket().requests_to("push.register")
	socket().reply(sent[1], null)
	socket().reply(sent[0], null, 1000)
	step()
	check_eq([client.push.get_current_token(), client.push.is_registered()], ["vendor-token-2", true])


func test_a_token_registered_directly_is_remembered() -> void:
	open()
	begin(client.push.register, [{"provider": "huawei", "token": "direct"}])
	answer("push.register")
	check_eq([client.push.get_current_token(), client.push.is_registered()], ["direct", true])
	reconnect()
	check_eq(body("push.register"), {"provider": "huawei", "token": "direct"})

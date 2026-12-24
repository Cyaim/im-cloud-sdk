extends "support/connection_test_case.gd"
## The wiring of ImClient, the parts of typescript/src/client.ts that belong to the connection. Its
## tests in TypeScript are spread over the cursor suites.


func test_drives_itself_from_the_scene_tree_even_while_the_game_is_paused() -> void:
	var client := new_client()
	var tree: SceneTree = Engine.get_main_loop()
	tree.root.add_child(client)
	tree.paused = true
	client.connect_to_server()
	socket().accept()
	for i in 3:
		await tree.process_frame
	tree.paused = false
	check_eq(client.get_state(), State.OPEN)


func test_connect_then_invoke() -> void:
	var client := new_client()
	var outcome := []
	var use := func() -> void:
		outcome.append(await client.connect_to_server())
		outcome.append(await client.invoke("example.newThing", {"id": 7}))
	use.call()
	accept()
	check_eq(socket().raw_sent[-1].get_slice('"target":', 1), '"example.newThing","body":{"id":7}}')
	socket().reply_latest("example.newThing", {"ok": true})
	step()
	check(outcome.size() == 2 and outcome[0].ok, "connect_to_server did not succeed")
	check_eq(outcome[1].data, {"ok": true})


func test_hands_messages_and_events_to_the_application() -> void:
	var client := open_client()
	var messages := []
	var reads := []
	client.message_received.connect(messages.append)
	var off := client.on_event(ImPushTarget.Read, reads.append)

	socket().push("evt.message", {"messageId": "9", "seq": "3", "content": {"text": "hi"}})
	socket().push("evt.message", null)
	socket().push("evt.read", {"readSeq": 3})
	step()
	off.call()
	socket().push("evt.read", {"readSeq": 4})
	step()

	check_eq(messages.size(), 1)
	check_eq(messages[0].seq, 3)
	check_eq(messages[0].content, {"text": "hi"})
	check_eq(reads, [{"readSeq": 3}])


func test_each_listener_of_an_event_is_its_own_subscription() -> void:
	var client := open_client()
	var first := []
	var second := []
	client.on_event("evt.read", first.append)
	var off_second := client.on_event("evt.read", second.append)
	socket().push("evt.read", 1)
	step()
	off_second.call()
	off_second.call()
	socket().push("evt.read", 2)
	step()
	check_eq(first, [1, 2])
	check_eq(second, [1])


func test_a_listener_subscribed_twice_is_called_twice_until_each_is_ended() -> void:
	var client := open_client()
	var seen := []
	var listener := func(payload: Variant) -> void: seen.append(payload)
	var offs: Array[Callable] = [
		client.on_event("evt.read", listener), client.on_event("evt.read", listener)]
	for payload in 3:
		socket().push("evt.read", payload)
		step()
		if payload < 2:
			offs[payload].call()
	check_eq(seen, [0, 0, 1])


func test_reports_every_state_once() -> void:
	var client := new_client()
	var states := []
	client.state_changed.connect(states.append)
	client.connect_to_server()
	accept()
	socket().die()
	step()
	client.disconnect_from_server()
	client.disconnect_from_server()
	check_eq(states, [State.CONNECTING, State.OPEN, State.RECONNECTING, State.CLOSED])


func test_without_options_every_call_says_so() -> void:
	var client := ImClient.new()
	_subject = client
	check_eq(client.get_state(), State.IDLE)
	check_error(client.start("msg.send"), ImErrorCode.InvalidArgument)
	client.poll()
	client.disconnect_from_server()

	client.configure(options())
	client.connect_to_server()
	accept()
	check_eq(client.get_state(), State.OPEN)


func test_freeing_the_client_closes_the_socket_and_settles_what_was_waiting() -> void:
	var client := open_client()
	var call := client.start("msg.send")
	client.invoke("conv.list")
	_subject = null
	client.free()
	check_error(call, 1004)
	check_eq(sockets[0].closed_with, [1000, "client-close"])


func test_leaks_nothing_once_let_go() -> void:
	var connection := open_connection()
	connection.request("msg.send")
	connection.close()
	step(60000)
	check_eq(connection.get_timers().pending_count(), 0)

	var alive: WeakRef = weakref(connection)
	_subject = null
	connection = null
	check(alive.get_ref() == null, "something still holds the connection")

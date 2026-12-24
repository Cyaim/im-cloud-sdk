extends "support/delivery_test_case.gd"
## Ported from typescript/test/ordering.test.ts. CONTRACT §7.6: within a conversation, messages reach the
## application in seq order and one at a time.


func test_delivers_in_order_across_a_repair() -> void:
	start_and_sync(with_store())
	live("c1", [1, 5])
	check_repair(0, "c1", 2, 4)
	answer_repair(0, 2, 4)
	check_eq(seqs(), [1, 2, 3, 4, 5])


func test_live_messages_wait_behind_a_repair_in_progress() -> void:
	start_and_sync(with_store())
	live("c1", [1, 5])
	live("c1", [6, 7])
	check_eq(seqs(), [1])
	answer_repair(0, 2, 4)
	check_eq(seqs(), [1, 2, 3, 4, 5, 6, 7])
	check_eq(repair_count(), 1)


func test_one_conversation_does_not_wait_for_another() -> void:
	start_and_sync(with_store())
	live("c1", [1, 9])
	live("c2", [1])
	check_eq(trail(), ["c1:1", "c2:1"])


func test_keeps_delivering_after_a_listener_breaks() -> void:
	start_and_sync(with_store())
	var broken := []
	client.message_received.connect(func(_message: Dictionary) -> void:
		broken.append(1)
		var nothing: Variant = null
		nothing.explode())
	live("c1", [1, 2])
	check_eq(broken.size(), 2)
	check_eq(engine_log.take().size(), 2, "script errors, all of them the listener's")
	check_eq(seqs(), [1, 2])
	check_eq(client.get_delivered_seq("c1"), 2)


func test_a_listener_may_call_back_into_the_sdk() -> void:
	start_and_sync(with_store())
	var totals := []
	client.message_received.connect(func(received: Dictionary) -> void:
		client.commit(received.conversationId, received.seq)
		totals.append((await client.invoke("conv.unreadTotal")).data))
	live("c1", [1])
	check_eq(client.get_committed_seq("c1"), 1)
	socket().reply_latest("conv.unreadTotal", 12)
	step()
	check_eq(totals, [12])


func test_a_listener_may_disconnect() -> void:
	# TypeScript delivers in a microtask so that this is safe. Here delivery happens inside poll(), after
	# the SDK has updated its own state.
	start_and_sync(with_store())
	client.message_received.connect(func(_message: Dictionary) -> void: client.disconnect_from_server())
	socket().push("evt.message", message(1, "c1"))
	socket().push("evt.message", message(2, "c1"))
	check_eq(seqs(), [], "nothing arrives outside poll()")
	step()
	check_eq(seqs(), [1])
	check_eq(client.get_state(), State.CLOSED)
	check_eq(client._connection.get_timers().pending_count(), 0)

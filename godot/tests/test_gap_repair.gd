extends "support/delivery_test_case.gd"
## Ported from typescript/test/gap-repair.test.ts, and the part of room.test.ts about messages that have
## no seq.


func test_fetches_a_skipped_range_before_the_message_that_revealed_it() -> void:
	start_and_sync(with_store())
	live("s_a_b", [1, 4])
	check_repair(0, "s_a_b", 2, 3)
	check_eq(requests("msg.sync")[0].body, {
		"conversationId": "s_a_b", "fromSeq": 2, "toSeq": 3, "limit": 2, "ascending": true})
	answer_repair(0, 2, 3)
	check_eq(seqs("s_a_b"), [1, 2, 3, 4])


func test_hands_over_the_message_even_when_the_repair_fails() -> void:
	start_and_sync(with_store())
	live("c1", [1, 4])
	refuse_repair(0, ImErrorCode.InternalError)
	check_eq(seqs(), [1, 4])


func test_drops_a_duplicate() -> void:
	start_and_sync(with_store())
	live("c1", [1])
	live("c1", [1])
	check_eq(seqs(), [1])


func test_a_message_without_a_seq_is_delivered_and_moves_nothing() -> void:
	start_and_sync(with_store())
	live("c1", [0, 1])
	check_eq(seqs(), [0, 1])
	check_eq(repair_count(), 0)


func test_takes_the_jump_and_asks_for_a_reload_when_the_gap_is_too_wide() -> void:
	var made := with_store()
	made.max_auto_repair_seq = 10
	start_and_sync(made)
	live("c1", [1, 50000])
	check_eq(repair_count(), 0)
	check_eq(seqs(), [1, 50000])
	check_eq(reloads, ["c1"] as Array[String])


func test_repairs_what_arrived_during_a_disconnection() -> void:
	start_and_sync(with_store())
	live("c1", [4])
	client.commit("c1", 4)
	reconnect()
	check_eq(reported().convSeqs, {"c1": 4})
	answer_run({"c1": 6}, {"gapsFrom": {"c1": 5}})
	check_repair(0, "c1", 5, 6)
	answer_repair(0, 5, 6)
	check_eq(seqs(), [4, 5, 6])


func test_takes_the_position_of_a_conversation_seen_for_the_first_time() -> void:
	start_and_sync(with_store(), {"brand-new": 812})
	check_eq(repair_count(), 0)
	check_eq(delivered.size(), 0)
	live("brand-new", [813])
	check_eq(delivered.size(), 1)
	check_eq(repair_count(), 0)
	check_eq(client.get_state(), State.OPEN)


func test_a_failed_run_leaves_the_cursors_so_the_next_message_repairs() -> void:
	start_and_sync(with_store())
	live("c1", [4])
	client.commit("c1", 4)
	reconnect()
	refuse_run(ImErrorCode.InternalError)
	check_eq(errors.size(), 1, "a refusal on a live connection is reported")
	live("c1", [7])
	check_repair(0, "c1", 5, 6)


func test_a_run_cut_short_by_the_connection_is_not_reported() -> void:
	start(with_store())
	reconnect()
	client.disconnect_from_server()
	check_eq(errors.size(), 0)


func test_the_echo_of_an_own_message_is_a_duplicate() -> void:
	start_and_sync(with_store())
	send("s_a_b", 1)
	live("s_a_b", [1])
	check_eq(delivered.size(), 0)
	check_eq(client.get_delivered_seq("s_a_b"), 1)
	check_eq(client.get_committed_seq("s_a_b"), 0)


func test_invoke_moves_no_cursor() -> void:
	start_and_sync(with_store({"c1": 1}))
	client.invoke("msg.sync", {"conversationId": "c1"})
	client.invoke("msg.send", {"conversationId": "c1"})
	answer_repair(0, 2, 5)
	socket().reply_latest("msg.send", {"seq": 9, "conversationId": "c1"})
	step()
	check_eq(client.get_delivered_seq("c1"), 1)
	check_eq(delivered.size(), 0)
	check_eq(repair_count(), 1)


func test_a_room_message_asks_for_no_repair_and_moves_no_cursor() -> void:
	start_and_sync(with_store())
	live("c1", [1])
	client.commit("c1", 1)
	var before := client.get_cursor_snapshot()
	var saves := store().saves.size()
	for seq: Variant in [0, "0", 0, 0]:
		var room_message := message(0, "r_lobby")
		room_message.seq = seq
		socket().push("evt.message", room_message)
	step()
	check_eq(trail(), ["c1:1", "r_lobby:0", "r_lobby:0", "r_lobby:0", "r_lobby:0"])
	check_eq(repair_count(), 0)
	check_eq(reloads.size(), 0)
	check_eq(client.get_cursor_snapshot(), before)
	check_eq(store().saves.size(), saves)
	live("c1", [2])
	check_eq(client.get_delivered_seq("c1"), 2)
	check_eq(repair_count(), 0)


func test_a_room_message_does_not_wait_behind_a_repair() -> void:
	start_and_sync(with_store())
	live("c1", [1, 4])
	live("r_lobby", [0])
	check_eq(trail(), ["c1:1", "r_lobby:0"])
	answer_repair(0, 2, 3)
	check_eq(trail(), ["c1:1", "r_lobby:0", "c1:2", "c1:3", "c1:4"])


func test_a_room_message_is_never_reported_as_a_position() -> void:
	start_and_sync(with_store())
	live("r_lobby", [0])
	client.commit("r_lobby", 0)
	reconnect()
	check_eq(reported().convSeqs, {})

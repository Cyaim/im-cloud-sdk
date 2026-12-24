extends "support/delivery_test_case.gd"
## Ported from typescript/test/cursor.test.ts: the cold-start model of CONTRACT §5. A client that
## reports no position gets no gap from the server, takes the newest position for its own, and never asks
## for what lies between. Nothing goes wrong visibly, so each test is one shape of that.

const ImMemoryCursorStore := preload("res://addons/cyaim_im/im_memory_cursor_store.gd")
const ImFileCursorStore := preload("res://addons/cyaim_im/im_file_cursor_store.gd")


func test_restores_cursors_from_the_store_and_reports_them_in_the_first_run() -> void:
	start(with_store({"c1": 100}, T))
	check_eq(reported(), {"convSeqs": {"c1": 100}, "conversationCursor": T, "limit": 200})
	check_eq(socket().raw_sent[0].get_slice('"body":', 1),
			'{"convSeqs":{"c1":100},"conversationCursor":%d,"limit":200}}' % T, "integers on the wire")
	check_eq(client.get_restored_conversation_count(), 1)


func test_stamps_every_snapshot_with_host_app_and_user() -> void:
	var made := with_store()
	made.user_id = "bob"
	start_and_sync(made)
	check_eq(store().load_count, 1)
	live("c1", [1, 2, 3, 4, 5])
	client.commit("c1", 5)
	check_eq(store().current, {
		"convSeqs": {"c1": 5}, "conversationCursor": 0, "scope": "im.test|demo|bob"})


func test_refuses_cursors_that_belong_to_another_account() -> void:
	var made := with_store({"c1": 100}, T)
	made.cursor_store.current.scope = "im.test|demo|alice"
	made.user_id = "bob"
	start(made)
	check_eq(reported().convSeqs, {})
	check_eq(reported().conversationCursor, 0)
	check_eq(client.get_restored_conversation_count(), 0)
	check(client.is_cursor_scope_rejected(), "not said to be rejected")
	check(not client.has_cursor_store_failed(), "said to have failed")
	var warnings: PackedStringArray = engine_log.take_warnings()
	check_eq(warnings.size(), 1)
	check(warnings[0].contains("im.test|demo|alice") and warnings[0].contains("§5.3"), warnings[0])


func test_accepts_a_snapshot_of_its_own_account() -> void:
	var made := with_store({"c1": 100}, 7)
	made.cursor_store.current.scope = "im.test|demo|alice"
	start(made)
	check_eq(reported().convSeqs, {"c1": 100})
	check(not client.is_cursor_scope_rejected(), "rejected")


func test_reads_the_store_once_however_often_it_connects() -> void:
	start_and_sync(with_store({"c1": 7}))
	client.connect_to_server()
	reconnect()
	client.disconnect_from_server()
	client.connect_to_server()
	accept()
	check_eq(store().load_count, 1)
	check_eq(reported().convSeqs, {"c1": 7})


func test_warns_once_when_the_store_keeps_nothing() -> void:
	var made := options()
	made.cursor_store = ImMemoryCursorStore.new()
	start_and_sync(made)
	reconnect()
	check_eq(client.get_restored_conversation_count(), 0)
	check(not client.has_cursor_store_failed(), "said to have failed")
	var warnings: PackedStringArray = engine_log.take_warnings()
	check_eq(warnings.size(), 1)
	check(warnings[0].contains("keeps no cursors") and warnings[0].contains("§5.3"), warnings[0])


func test_adopts_nothing_when_the_store_cannot_be_read() -> void:
	# What a store returns by saying so, by a script error in `-> Variant` and in `-> Dictionary`, and
	# by holding something that is not a snapshot.
	for answer: Variant in [
		ERR_FILE_CORRUPT, {}, [], "text",
		{"convSeqs": {"c1": "x"}}, {"convSeqs": {"c1": -1}}, {"convSeqs": []},
		{"convSeqs": {}, "conversationCursor": "x"},
	]:
		var made := with_store()
		made.cursor_store.load_answer = answer
		start(made)
		var what := var_to_str(answer)
		check_eq(errors_about("could not be read").size(), 1, what)
		check(client.has_cursor_store_failed(), what)
		check_eq(client.get_state(), State.OPEN, what)
		step(100)
		check_eq(requests("conn.sync").size(), 0, what)

		# No cursors, but still a chat.
		live("c1", [9])
		check_eq(client.get_delivered_seq("c1"), 9, what)
		check_eq(client.get_committed_seq("c1"), 0, what)
		check_eq(seqs(), [9], what)
		check_eq(store().attempts.size(), 0, what)

		# Not read again either: a second answer would adopt what the first refused to.
		store().load_answer = null
		reconnect()
		check_eq(store().load_count, 1, what)
		check_eq(requests("conn.sync").size(), 0, what)
		client.disconnect_from_server()


## The store the README tells people to write, taken from the README so that the two cannot differ.
func _readme_store(database: Object) -> RefCounted:
	var readme := read_sdk_file("godot/README.md").replace("\r\n", "\n")
	var start := readme.find("class_name MyCursorStore\n")
	check(start >= 0, "the README has no example store")
	var source := readme.substr(start, readme.find("```", start) - start)
	source = source.trim_prefix("class_name MyCursorStore\n").replace(
			"extends ImCursorStore\n", 'extends "res://addons/cyaim_im/im_cursor_store.gd"\nvar my_database\n')
	var script := GDScript.new()
	script.source_code = source
	check_eq(script.reload(), OK, "the README example does not compile")
	var made: RefCounted = script.new()
	made.my_database = database
	return made


class Database:
	var row: Variant = {"found": false, "text": ""}

	func read(_key: String) -> Variant:
		return row

	func write(_key: String, text: String) -> bool:
		row = {"found": true, "text": text}
		return true


class BrokenDatabase extends Database:
	func read(_key: String) -> Variant:
		var connection: Variant = null
		return connection.query()


class BrokenTypedDatabase extends Database:
	func read(_key: String) -> Dictionary:
		var connection: Variant = null
		return connection.query()


func test_the_example_store_of_the_readme_works() -> void:
	var database := Database.new()
	for committed in [812, 813]:
		var made := options()
		made.cursor_store = _readme_store(database)
		start_and_sync(made, {"c1": 812})
		check(not client.has_cursor_store_failed(), "failed to load")
		check_eq(client.get_committed_seq("c1"), committed)
		live("c1", [813])
		client.commit("c1", 813)
		client.disconnect_from_server()


func test_the_example_store_of_the_readme_never_takes_a_failed_read_for_a_new_install() -> void:
	var damaged := Database.new()
	damaged.row = {"found": true, "text": '{"convSeqs":{"c1"'}
	var empty := Database.new()
	empty.row = {"found": true, "text": ""}
	for database: Database in [BrokenDatabase.new(), BrokenTypedDatabase.new(), damaged, empty]:
		var made := options()
		made.cursor_store = _readme_store(database)
		start(made)
		check(client.has_cursor_store_failed(), "taken for a new install")
		check_eq(errors_about("could not be read").size(), 1)
		check_eq(requests("conn.sync").size(), 0)
		client.disconnect_from_server()
	# The database's own.
	engine_log.take()


func test_recovers_from_a_damaged_file_as_the_readme_says() -> void:
	var path := "user://test-damaged-cursors.json"
	FileAccess.open(path, FileAccess.WRITE).store_string('{"convSeqs":')
	var made := options()
	made.cursor_store = ImFileCursorStore.new(path)
	start(made)
	check(client.has_cursor_store_failed(), "a damaged file was accepted")

	client.disconnect_from_server()
	DirAccess.remove_absolute(made.cursor_store.get_file_path())
	client.configure(made)
	client.commit("c1", 40)
	client.connect_to_server()
	accept()
	check(not client.has_cursor_store_failed(), "still failed")
	check_eq(reported().convSeqs, {"c1": 40})
	answer_run({"c1": 42})
	check_repair(0, "c1", 41, 42)
	DirAccess.remove_absolute(path)


func test_one_save_at_a_time_and_in_order() -> void:
	start_and_sync(with_store({"c1": 1}))
	store().hold_saves = true
	for seq in [2, 3, 4]:
		live("c1", [seq])
		client.commit("c1", seq)
		client.flush_cursors()
	var positions := func(snapshots: Array) -> Array:
		return snapshots.map(func(s: Dictionary) -> int: return s.convSeqs.c1)
	check_eq(positions.call(store().attempts), [2], "started before the first had returned")
	store().save_released.emit()
	check_eq(positions.call(store().saves), [2])
	check_eq(positions.call(store().attempts), [2, 4], "the rest go in one save, once it had")
	live("c1", [5])
	client.commit("c1", 5)
	store().save_released.emit()
	store().save_released.emit()
	check_eq(positions.call(store().saves), [2, 4, 5])
	check_eq(positions.call(store().attempts), [2, 4, 5])
	check_eq(store().most_in_flight, 1)
	check_eq(store().in_flight, 0)


func test_saves_nothing_after_a_failed_load() -> void:
	var made := with_store()
	made.cursor_store.load_answer = ERR_FILE_CORRUPT
	create(made)
	client.commit("before", 5)
	client.connect_to_server()
	accept()
	client.commit("c1", 42)
	client.flush_cursors()
	step(5000)
	check_eq(store().attempts.size(), 0)
	check_eq(client.get_committed_seq("c1"), 0)


func test_the_adoption_write_is_finished_before_the_next_page_is_requested() -> void:
	start(with_store())
	store().hold_saves = true
	answer_run({"brand-new": 812}, {"hasMore": true, "nextCursor": "page-2"})
	check_eq(store().attempts.back().convSeqs, {"brand-new": 812})
	step(100)
	check_eq(requests("conn.sync").size(), 1, "did not wait for the write")
	store().save_released.emit()
	check_eq(requests("conn.sync").size(), 2)
	check_eq(reported().cursor, "page-2")


func test_a_page_of_first_sight_conversations_is_one_write() -> void:
	start(with_store())
	answer_run({"a": 1, "b": 2, "c": 3}, {"hasMore": true, "nextCursor": "p2"})
	check_eq(store().attempts.size(), 1)
	check_eq(store().current.convSeqs, {"a": 1, "b": 2, "c": 3})


func test_adopts_a_first_sight_conversation_instead_of_replaying_its_history() -> void:
	start_and_sync(with_store(), {"brand-new": 812})
	check_eq(client.get_committed_seq("brand-new"), 812)
	check_eq(repair_count(), 0)
	check_eq(delivered.size(), 0)
	live("brand-new", [813])
	check_eq(delivered.size(), 1)
	check_eq(repair_count(), 0)


func test_never_adopts_a_conversation_the_store_knows() -> void:
	start_and_sync(with_store({"c1": 4}), {"c1": 6})
	check_eq(client.get_committed_seq("c1"), 4)
	check_repair(0, "c1", 5, 6)


func test_reports_the_committed_position_never_the_delivered_one() -> void:
	start_and_sync(with_store({"c1": 3}))
	live("c1", [4, 5])
	check_eq(client.get_delivered_seq("c1"), 5)
	check_eq(client.get_committed_seq("c1"), 3)
	reconnect()
	check_eq(reported().convSeqs, {"c1": 3})


func test_deliveredResetsToBaselineOnReconnect() -> void:
	# CONTRACT §10 case 7: not again in this process, again after a cold start.
	start_and_sync(with_store({"c1": 3}))
	live("c1", [4, 5])
	reconnect()
	check_eq(client.get_delivered_seq("c1"), 5)
	answer_run({"c1": 5}, {"gapsFrom": {"c1": 4}})
	check_eq(repair_count(), 0)
	check_eq(seqs(), [4, 5])

	restart()
	check_eq(reported().convSeqs, {"c1": 3})
	check_eq(client.get_delivered_seq("c1"), 3)
	answer_run({"c1": 5}, {"gapsFrom": {"c1": 4}})
	check_repair(0, "c1", 4, 5)
	answer_repair(0, 4, 5)
	check_eq(seqs(), [4, 5])


func test_ignores_a_commit_that_goes_backwards() -> void:
	start_and_sync(with_store())
	live("c1", range(1, 11))
	client.commit("c1", 10)
	client.commit("c1", 4)
	check_eq(client.get_committed_seq("c1"), 10)


func test_a_message_without_a_seq_touches_neither_cursor() -> void:
	start_and_sync(with_store())
	live("room-1", [0, 0])
	check_eq(delivered.size(), 2)
	check_eq(client.get_delivered_seq("room-1"), 0)
	check_eq(client.get_committed_seq("room-1"), 0)
	check_eq(store().attempts.size(), 0)
	check_eq(repair_count(), 0)


func test_saves_a_commit() -> void:
	start_and_sync(with_store())
	live("c1", range(1, 13))
	client.commit("c1", 12)
	check_eq(store().seq_of("c1"), 12)
	check_eq(client.get_cursor_snapshot().convSeqs, {"c1": 12})


func test_commits_share_a_write_which_still_comes_before_the_next_run() -> void:
	var made := with_store()
	made.cursor_flush_interval_ms = 1000
	start_and_sync(made)
	live("c1", [1, 2, 3])
	var before := store().saves.size()
	for seq in [1, 2, 3]:
		client.commit("c1", seq)
	check_eq(store().saves.size(), before)
	reconnect()
	check_eq(store().saves.size(), before + 1)
	check_eq(store().seq_of("c1"), 3)
	check_eq(reported().convSeqs, {"c1": 3})

	answer_run()
	live("c1", [4])
	client.commit("c1", 4)
	step(999)
	check_eq(store().seq_of("c1"), 3)
	step(1)
	check_eq(store().seq_of("c1"), 4, "no later than the interval")


func test_an_oversized_gap_after_a_connect_moves_the_cursor_and_asks_for_a_reload() -> void:
	var made := with_store({"c1": 4})
	made.max_auto_repair_seq = 10
	start_and_sync(made, {"c1": 100000})
	check_eq(reloads, ["c1"] as Array[String])
	check_eq(client.get_committed_seq("c1"), 100000)
	check_eq(store().seq_of("c1"), 100000)
	check_eq(repair_count(), 0)


func test_an_oversized_live_gap_does_the_same() -> void:
	var made := with_store()
	made.max_auto_repair_seq = 10
	start_and_sync(made)
	live("c1", [1, 50000])
	check_eq(reloads, ["c1"] as Array[String])
	check_eq(repair_count(), 0)
	check_eq(seqs(), [1, 50000])
	check_eq(client.get_committed_seq("c1"), 49999)


func test_a_seq_sent_as_a_string_is_a_number() -> void:
	start_and_sync(with_store())
	live("c1", [1])
	var quoted := message(4, "c1")
	quoted.seq = "4"
	socket().push("evt.message", quoted)
	step()
	check_repair(0, "c1", 2, 3)
	answer_repair(0, 2, 3)
	check_eq(seqs(), [1, 2, 3, 4])
	check_eq(client.get_delivered_seq("c1"), 4)


func test_a_cursor_stored_as_a_string_is_a_number() -> void:
	start(with_store({"c1": "100"}))
	check_eq(client.get_committed_seq("c1"), 100)
	check_eq(reported().convSeqs, {"c1": 100})


func test_a_client_without_a_store_refuses_to_connect() -> void:
	# TypeScript makes the store a required argument; here nothing is, so connecting is where it is said.
	var made := options()
	made.cursor_store = null
	create(made)
	var outcome := []
	(func() -> void: outcome.append(await client.connect_to_server())).call()
	check_eq(outcome.size(), 1)
	check_eq(outcome[0].error.code, ImErrorCode.InvalidArgument)
	check(outcome[0].error.message.contains("cursor_store"), outcome[0].error.message)
	check_eq(sockets.size(), 0)


func test_a_file_store_carries_a_cursor_across_a_restart() -> void:
	var path := "user://test-restart/cursors.json"
	DirAccess.remove_absolute(path)
	var made := options()
	made.cursor_store = ImFileCursorStore.new(path)
	start_and_sync(made, {"c1": 249})
	live("c1", [250])
	client.commit("c1", 250)
	client.disconnect_from_server()

	var made_again := options()
	made_again.cursor_store = ImFileCursorStore.new(path)
	start(made_again)
	check_eq(reported().convSeqs, {"c1": 250})
	DirAccess.remove_absolute(path)


func test_disconnecting_while_the_store_loads_calls_the_connect_off() -> void:
	var made := with_store({"c1": 5})
	made.cursor_store.hold_load = true
	create(made)
	var outcome := []
	var connect_once := func() -> void: outcome.append(await client.connect_to_server())
	connect_once.call()
	client.disconnect_from_server()
	check_eq(outcome.size(), 1, "still waiting for the store")
	check_eq(outcome[0].error.code, ImErrorCode.Unauthorized)
	check_eq(sockets.size(), 0)

	# A new attempt waits for the same load.
	connect_once.call()
	check_eq(sockets.size(), 0)
	store().load_released.emit()
	accept()
	check_eq(outcome.size(), 2)
	check(outcome[1].ok, "the second connect failed")
	check_eq(store().load_count, 1)
	check_eq(reported().convSeqs, {"c1": 5})


func test_a_store_may_finish_after_the_client_is_gone() -> void:
	var made := with_store({"c1": 1})
	start_and_sync(made)
	live("c1", [2])
	made.cursor_store.hold_saves = true
	client.commit("c1", 2)
	live("c2", [7])
	_clients.erase(client)
	client.free()
	# Any script error in what resumes here fails the test.
	made.cursor_store.save_released.emit()
	made.cursor_store.save_released.emit()
	check_eq(made.cursor_store.current.convSeqs, {"c1": 2, "c2": 6})

	var loading := with_store()
	loading.cursor_store.hold_load = true
	create(loading)
	client.connect_to_server()
	_clients.erase(client)
	client.free()
	loading.cursor_store.load_released.emit()


func test_pending_commits_are_written_when_the_application_may_be_killed() -> void:
	var made := with_store()
	made.cursor_flush_interval_ms = 60000
	start_and_sync(made)
	for what in [Node.NOTIFICATION_APPLICATION_PAUSED, Node.NOTIFICATION_APPLICATION_FOCUS_OUT,
			Node.NOTIFICATION_WM_CLOSE_REQUEST]:
		var next := client.get_delivered_seq("c1") + 1
		live("c1", [next])
		client.commit("c1", next)
		client.notification(what)
		check_eq(store().seq_of("c1"), next)

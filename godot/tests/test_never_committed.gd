extends "support/delivery_test_case.gd"
## Ported from typescript/test/never-committed.test.ts: a conversation the application was shown but never
## committed (CONTRACT §5.2). Taking it for first sight after a reconnect lost one message in 151.

const ImCursors := preload("res://addons/cyaim_im/im_cursors.gd")
const ImTimers := preload("res://addons/cyaim_im/im_timers.gd")


func test_gets_what_landed_while_disconnected_once_and_nothing_it_had() -> void:
	start_and_sync(with_store())
	live("c1", [1, 2, 3, 4, 5])
	reconnect()
	check_eq(reported().convSeqs, {"c1": 0}, "the adoption point, never anything above it")
	check_eq(client.get_delivered_seq("c1"), 5)
	answer_run({"c1": 8})
	check_repair(0, "c1", 6, 8)
	answer_repair(0, 6, 8)
	check_eq(client.get_committed_seq("c1"), 0)
	check(store().saves.all(func(s: Dictionary) -> bool: return s.convSeqs.get("c1", 0) == 0),
			"something above the adoption point was written")

	reconnect()
	check_eq(client.get_delivered_seq("c1"), 8)
	answer_run({"c1": [10, T + 1]})
	check_repair(0, "c1", 9, 10)
	answer_repair(0, 9, 10)

	reconnect()
	answer_run({"c1": [10, T + 1]})
	check_eq(repair_count(), 0)
	check_eq(seqs(), range(1, 11))


func test_resumes_below_a_hole_not_at_the_highest_seq() -> void:
	start_and_sync(with_store())
	live("c1", [1, 2, 4])
	refuse_repair(0, ImErrorCode.InternalError)
	check_eq(client.get_delivered_seq("c1"), 4)
	reconnect()
	check_eq(client.get_delivered_seq("c1"), 2)
	answer_run({"c1": 5})
	check_repair(0, "c1", 3, 5)
	answer_repair(0, 3, 5)
	check_eq(seqs(), [1, 2, 4, 3, 4, 5])


func test_repairs_a_conversation_adopted_at_zero() -> void:
	start_and_sync(with_store(), {"c1": 0})
	live("c1", [1, 2])
	reconnect()
	check_eq(reported().convSeqs, {"c1": 0})
	check_eq(client.get_delivered_seq("c1"), 2)
	answer_run({"c1": [4, T + 1]})
	check_repair(0, "c1", 3, 4)
	answer_repair(0, 3, 4)
	check_eq(seqs(), [1, 2, 3, 4])


func test_a_hidden_page_moves_the_mark_by_exactly_what_it_read() -> void:
	var made := with_store()
	made.max_auto_repair_seq = 1000
	start_and_sync(made)
	live("c1", [1, 2])
	reconnect()
	answer_run({"c1": 600})
	check_repair(0, "c1", 3, 600)
	answer_repair(0, 1, 0, {"hasMore": true, "maxSeq": 600})
	check_repair(1, "c1", 503, 600)
	reconnect()
	check_eq(client.get_delivered_seq("c1"), 502)
	answer_run({"c1": 600})
	check_repair(0, "c1", 503, 600)


func test_hands_over_a_hole_the_live_path_stepped_past() -> void:
	start_and_sync(with_store())
	live("c1", [1, 2, 3])
	reconnect()
	live("c1", [12])
	check_repair(0, "c1", 4, 11)
	refuse_repair(0, ImErrorCode.InternalError)
	check_eq(client.get_delivered_seq("c1"), 12)
	answer_run({"c1": 12})
	check_repair(1, "c1", 4, 12)
	answer_repair(1, 4, 12)
	check_eq(seqs(), [1, 2, 3, 12, 4, 5, 6, 7, 8, 9, 10, 11, 12])

	reconnect()
	check_eq(client.get_delivered_seq("c1"), 12)
	answer_run({"c1": 12})
	check_eq(repair_count(), 0)


func test_repairs_a_conversation_known_at_zero_from_one() -> void:
	start_and_sync(with_store({"c1": 0}))
	live("c1", [5])
	check_repair(0, "c1", 1, 4)
	refuse_repair(0, ImErrorCode.InternalError)
	reconnect()
	check_eq(client.get_delivered_seq("c1"), 0)
	live("c1", [13])
	check_repair(0, "c1", 1, 12)
	refuse_repair(0, ImErrorCode.InternalError)
	answer_run({"c1": 12})
	check_repair(1, "c1", 1, 12)
	answer_repair(1, 1, 12)
	check_eq(seqs(), [5, 13] + range(1, 13))

	# 13 was above the mark, so it is owed once more, and nothing below it.
	reconnect()
	answer_run({"c1": [13, T + 1]})
	check_repair(0, "c1", 13, 13)
	answer_repair(0, 13, 13)
	reconnect()
	answer_run({"c1": [13, T + 1]})
	check_eq(repair_count(), 0)
	check_eq(seqs(), [5, 13] + range(1, 14))
	check_eq(client.get_committed_seq("c1"), 0)


func test_judges_a_committed_conversation_by_the_mark_too() -> void:
	start_and_sync(with_store({"c1": 3}))
	reconnect()
	live("c1", [12])
	check_repair(0, "c1", 4, 11)
	refuse_repair(0, ImErrorCode.InternalError)
	answer_run({"c1": 12}, {"gapsFrom": {"c1": 4}})
	check_repair(1, "c1", 4, 12)
	answer_repair(1, 4, 12)
	check_eq(seqs(), [12, 4, 5, 6, 7, 8, 9, 10, 11, 12])
	client.commit("c1", 12)
	check_eq(client.get_committed_seq("c1"), 12)
	reconnect()
	check_eq(client.get_delivered_seq("c1"), 12)
	answer_run({"c1": 12})
	check_eq(repair_count(), 0)


func test_steps_the_mark_over_a_hidden_seq() -> void:
	start_and_sync(with_store())
	live("c1", [1, 2, 4])
	check_repair(0, "c1", 3, 3)
	answer_repair(0, 1, 0)
	for i in 2:
		reconnect()
		check_eq(client.get_delivered_seq("c1"), 4)
		answer_run({"c1": 4})
		check_eq(repair_count(), 0)
	check_eq(seqs(), [1, 2, 4])


func test_resumes_from_where_it_skipped_to() -> void:
	var made := with_store()
	made.max_auto_repair_seq = 10
	start_and_sync(made)
	live("c1", [1, 500])
	check_eq(reloads, ["c1"] as Array[String])
	reconnect()
	answer_run({"c1": 502}, {"gapsFrom": {"c1": 500}})
	check_repair(0, "c1", 501, 502)
	check_eq(client.get_committed_seq("c1"), 499)


# -------------------------------------------------------------------- the mark

func _loaded(conv_seqs := {}) -> ImCursors:
	var cursors := ImCursors.new(FakeCursorStore.new(conv_seqs), "scope", 0, ImTimers.new(clock.read))
	cursors.load_once()
	return cursors


func test_the_mark_starts_at_the_first_seq_and_moves_without_gaps() -> void:
	var cursors := _loaded()
	cursors.mark_delivered("c1", 7)
	check_eq(cursors.mark_of("c1"), 7)
	cursors.mark_delivered("c1", 8)
	cursors.mark_delivered("c1", 10)
	check_eq(cursors.mark_of("c1"), 8)
	check_eq(cursors.delivered_seq("c1"), 10)
	check(cursors.knows("c1"), "unknown")

	cursors.mark_range_received("c1", 9, 10)
	check_eq(cursors.mark_of("c1"), 10)
	cursors.mark_range_received("c1", 12, 20)
	check_eq(cursors.mark_of("c1"), 10, "stepped over a hole")

	check_eq(cursors.snapshot().convSeqs, {})
	check_eq(cursors._store.attempts.size(), 0)


func test_the_mark_survives_the_reset() -> void:
	var cursors := _loaded()
	for seq in [1, 2, 4]:
		cursors.mark_delivered("c1", seq)
	cursors.reset_delivered_to_baseline()
	check_eq(cursors.delivered_seq("c1"), 2)
	check_eq(cursors.mark_of("c1"), 2)
	check_eq(cursors.baseline_seq("c1"), 2)
	check(cursors.knows("c1"), "unknown")


func test_a_committed_conversation_resets_to_the_mark_too() -> void:
	var cursors := _loaded({"c1": 3})
	for seq in [4, 5, 7]:
		cursors.mark_delivered("c1", seq)
	cursors.reset_delivered_to_baseline()
	check_eq(cursors.delivered_seq("c1"), 5)
	check_eq(cursors.baseline_seq("c1"), 5)
	check_eq(cursors.committed_seq("c1"), 3)


func test_skipping_moves_the_mark() -> void:
	var cursors := _loaded()
	cursors.mark_delivered("c1", 1)
	cursors.skip_to("c1", 100)
	check_eq(cursors.mark_of("c1"), 100)
	cursors.mark_delivered("c1", 101)
	check_eq(cursors.mark_of("c1"), 101)


func test_adopting_moves_the_mark_and_zero_owes_everything_from_one() -> void:
	var cursors := _loaded()
	cursors.adopt({"c1": 50, "empty": 0})
	cursors.mark_delivered("c1", 52)
	check_eq(cursors.mark_of("c1"), 50)
	cursors.mark_delivered("c1", 51)
	check_eq(cursors.mark_of("c1"), 51)

	check(cursors.knows("empty"), "unknown")
	cursors.mark_delivered("empty", 2)
	check_eq(cursors.mark_of("empty"), 0)
	cursors.mark_delivered("empty", 1)
	cursors.mark_delivered("empty", 2)
	check_eq(cursors.mark_of("empty"), 2)
	check_eq(cursors.baseline_seq("empty"), 2)


func test_nothing_is_known_before_anything_is_received() -> void:
	var cursors := _loaded()
	check(not cursors.knows("c1"), "known")
	check_eq(cursors.mark_of("c1"), ImCursors.NO_MARK)
	check_eq(cursors.baseline_seq("c1"), 0)

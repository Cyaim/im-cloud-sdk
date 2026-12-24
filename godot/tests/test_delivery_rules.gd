extends "support/delivery_test_case.gd"
## Ported from typescript/test/delivery-rules.test.ts: CONTRACT §10 K1–K4, K7, K9 and K11, and for each
## rule a sequence that would lose a message for good if the rule were implemented carelessly.

const N := 40
const K := 20


func _run_k1() -> void:
	start_and_sync(with_store(), {"c1": N})
	live("c1", [N + 1, N + 2, N + 3])
	reconnect()
	check_eq(reported().convSeqs, {"c1": N}, "still reports the committed position")
	answer_run({"c1": [N + 5, T + 1]}, {"gapsFrom": {"c1": N + 1}})
	check_repair(0, "c1", N + 4, N + 5)
	answer_repair(0, N + 4, N + 5)


func test_K1_reconnectDoesNotReplayWhatWasHandedOver() -> void:
	_run_k1()
	check_eq(seqs(), [N + 1, N + 2, N + 3, N + 4, N + 5])
	check_eq(client.get_committed_seq("c1"), N, "nothing was committed")


func test_K2_selfComputedFromSeqBeatsGapsFrom() -> void:
	start_and_sync(with_store({"c1": K}))
	live("c1", [K + 1, K + 2, K + 3])
	reconnect()
	check_eq(reported().convSeqs, {"c1": K})
	answer_run({"c1": K + 5}, {"gapsFrom": {"c1": K + 1}})
	check_repair(0, "c1", K + 4, K + 5)
	check_eq(repair_count(), 1, "one repair, not one per source")


func test_K3_coldStartStillReplaysFromCommitted() -> void:
	_run_k1()
	restart()
	check_eq(reported().convSeqs, {"c1": N})
	check_eq(client.get_delivered_seq("c1"), N)
	answer_run({"c1": [N + 5, T + 1]}, {"gapsFrom": {"c1": N + 1}})
	check_repair(0, "c1", N + 1, N + 5)
	answer_repair(0, N + 1, N + 5)
	check_eq(seqs(), [N + 1, N + 2, N + 3, N + 4, N + 5])


func test_K4_liveFirstSightAdoptsAtSeqMinusOneBeforeHandover() -> void:
	var made := with_store()
	# Long enough that only a write that does not wait can explain what the listener finds.
	made.cursor_flush_interval_ms = 60000
	start_and_sync(made)
	var stored_at_handover := []
	client.message_received.connect(func(_message: Dictionary) -> void:
		stored_at_handover.append(made.cursor_store.seq_of("c1")))
	live("c1", [301])
	check_eq(stored_at_handover, [300], "in the store before the listener runs")
	check_eq(client.get_committed_seq("c1"), 300)
	check_eq(repair_count(), 0, "first sight is not a gap")

	restart()
	check_eq(reported().convSeqs, {"c1": 300})
	answer_run({"c1": 305}, {"gapsFrom": {"c1": 301}})
	check_repair(0, "c1", 301, 305)
	answer_repair(0, 301, 305)
	check_eq(seqs(), [301, 302, 303, 304, 305])
	check_eq(client.get_committed_seq("c1"), 300, "not adopted at maxSeq")


func test_K4_with_a_store_that_takes_time_the_message_waits_for_the_write() -> void:
	start_and_sync(with_store())
	store().hold_saves = true
	live("c1", [301, 302])
	check_eq(store().attempts.back().convSeqs, {"c1": 300})
	step(5000)
	check_eq(seqs(), [], "handed over before the write finished")
	store().save_released.emit()
	check_eq(seqs(), [301, 302])


func test_K7_commitNeverCrossesAHole() -> void:
	start_and_sync(with_store({"c1": 3}))
	live("c1", [4])
	client.commit("c1", 4)
	check_eq(store().seq_of("c1"), 4)

	# 8 reveals 5..7. That repair fails and 8 is handed over above the hole.
	live("c1", [8])
	refuse_repair(0, ImErrorCode.InternalError)
	check_eq(client.get_delivered_seq("c1"), 8)
	var writes := store().saves.size()
	client.commit("c1", 8)
	client.flush_cursors()
	check_eq(client.get_committed_seq("c1"), 4)
	check(store().saves.slice(writes).all(func(s: Dictionary) -> bool: return s.convSeqs.c1 == 4),
			"a write carried the commit over 5..7")
	check_eq(store().seq_of("c1"), 4)

	reconnect()
	check_eq(reported().convSeqs, {"c1": 4})
	answer_run({"c1": 8}, {"gapsFrom": {"c1": 5}})
	check_repair(0, "c1", 5, 8)
	answer_repair(0, 5, 8)
	check_eq(client.get_committed_seq("c1"), 8, "the held commit lands whole")
	check_eq(store().seq_of("c1"), 8)
	check_eq(seqs(), [4, 8, 5, 6, 7, 8])


func test_K9_adoptedAtZeroFirstLiveSeqThreeRepairsFirst() -> void:
	start_and_sync(with_store(), {"empty": 0})
	check_eq(client.get_cursor_snapshot().convSeqs, {"empty": 0})
	live("empty", [3])
	check_repair(0, "empty", 1, 2)
	check_eq(delivered.size(), 0, "3 was handed over before what it revealed")
	answer_repair(0, 1, 2)
	check_eq(seqs("empty"), [1, 2, 3])


func test_K11_ownSendAboveAHoleRepairsBeforeAdvancing() -> void:
	start_and_sync(with_store({"c1": K}))
	send("c1", K + 3)
	check_repair(0, "c1", K + 1, K + 2)
	check_eq(client.get_delivered_seq("c1"), K, "advanced before the hole was repaired")
	answer_repair(0, K + 1, K + 2)
	check_eq(client.get_delivered_seq("c1"), K + 3)
	check_eq(seqs(), [K + 1, K + 2])

	live("c1", [K + 3, K + 4])
	check_eq(seqs(), [K + 1, K + 2, K + 4], "the echo of the own message is a duplicate")
	check_eq(repair_count(), 1)
	check_eq(client.get_committed_seq("c1"), K, "sending commits nothing")


func test_K11_an_own_send_in_an_unknown_conversation_is_adopted_below_it_and_written() -> void:
	var made := with_store()
	made.cursor_flush_interval_ms = 60000
	start_and_sync(made)
	send("fresh", 7)
	check_eq(client.get_delivered_seq("fresh"), 7)
	check_eq(store().seq_of("fresh"), 6)
	check_eq(client.get_committed_seq("fresh"), 6)
	check_eq(repair_count(), 0, "first sight is not a gap")


func test_A_a_failed_hole_below_a_repaired_one_is_repaired_after_a_reconnect() -> void:
	# 3..4 fails; then 6..8 succeeds, a window above the mark. Moving the mark over it would lose 3..4.
	start_and_sync(with_store({"c1": 0}))
	live("c1", [1, 2])
	client.commit("c1", 2)
	live("c1", [5])
	refuse_repair(0, ImErrorCode.InternalError)
	live("c1", [9])
	check_repair(1, "c1", 6, 8)
	answer_repair(1, 6, 8)
	client.commit("c1", 9)
	check_eq(client.get_committed_seq("c1"), 2, "held below the hole at 3")

	reconnect()
	check_eq(client.get_delivered_seq("c1"), 2)
	check_eq(reported().convSeqs, {"c1": 2})
	answer_run({"c1": 9}, {"gapsFrom": {"c1": 3}})
	check_repair(0, "c1", 3, 9)
	answer_repair(0, 3, 9)
	check_eq(client.get_committed_seq("c1"), 9)
	for seq in range(1, 10):
		check(seqs().has(seq), "seq %d never arrived" % seq)


func test_A_a_resume_repair_cut_off_between_pages_continues_from_the_mark() -> void:
	start_and_sync(with_store({"c1": 10}), {"c1": 30}, {"gapsFrom": {"c1": 11}})
	answer_repair(0, 11, 15, {"hasMore": true})
	check_eq(repair_count(), 2)
	check_eq(client.get_delivered_seq("c1"), 15)

	reconnect()
	check_eq(client.get_delivered_seq("c1"), 15)
	answer_run({"c1": 30}, {"gapsFrom": {"c1": 11}})
	check_repair(0, "c1", 16, 30)
	answer_repair(0, 16, 30)
	check_eq(seqs(), range(11, 31))


func test_B_live_first_sight_during_a_run_that_lists_the_conversation_loses_nothing() -> void:
	start(with_store())
	live("c1", [301])
	check_eq(store().seq_of("c1"), 300)
	answer_run({"c1": 305})
	check_repair(0, "c1", 302, 305)
	answer_repair(0, 302, 305)
	check_eq(seqs(), [301, 302, 303, 304, 305])
	check_eq(client.get_committed_seq("c1"), 300)


func test_B_a_first_sight_adoption_that_cannot_be_written_is_reported() -> void:
	start_and_sync(with_store())
	store().failures = 1000
	live("c1", [301])
	check_eq(seqs(), [301])
	check(not errors_about("could not save").is_empty(), "the failure was silent")


func test_E_a_failed_repair_below_an_own_send_holds_every_commit_above_it() -> void:
	start_and_sync(with_store({"c1": K}))
	send("c1", K + 3)
	client.commit("c1", K + 3)
	check_eq(client.get_committed_seq("c1"), K)
	refuse_repair(0, ImErrorCode.InternalError)
	check_eq(client.get_delivered_seq("c1"), K + 3)
	live("c1", [K + 4])
	client.commit("c1", K + 4)
	client.flush_cursors()
	check_eq(client.get_committed_seq("c1"), K)
	check(store().saves.all(func(s: Dictionary) -> bool: return s.convSeqs.c1 == K),
			"something was written past the hole")

	reconnect()
	check_eq(reported().convSeqs, {"c1": K})
	answer_run({"c1": K + 4}, {"gapsFrom": {"c1": K + 1}})
	check_repair(0, "c1", K + 1, K + 4)
	answer_repair(0, K + 1, K + 4)
	check_eq(client.get_committed_seq("c1"), K + 4)
	for seq in [K + 1, K + 2, K + 4]:
		check(seqs().has(seq), "seq %d never arrived" % seq)

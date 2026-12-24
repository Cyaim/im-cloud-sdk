extends "support/delivery_test_case.gd"
## Ported from typescript/test/repair-outcomes.test.ts: what a repair came to, the retry on the same
## connection, and CONTRACT §10 K5, K6, K8, K10 and P1–P10. The jitter is drawn as 0 here, so a wait is
## 80 % of its base. The schedule itself is tested in test_backoff.gd.


func test_K5_failedRepairHoldsConversationCursor() -> void:
	start_and_sync(with_store({"c1": 10, "c2": 5}, T), {"c1": [12, T + 10], "c2": [7, T + 20]})
	check_repair(0, "c1", 11, 12)
	refuse_repair(0, ImErrorCode.InternalError)
	check_repair(1, "c2", 6, 7)
	answer_repair(1, 6, 7)
	client.flush_cursors()
	check_eq(conversation_cursor(), T, "one repair did not settle")
	check(store().saves.all(func(s: Dictionary) -> bool: return s.conversationCursor == T),
			"a write carried a newer conversationCursor")

	reconnect()
	check_eq(retry_delays(), [], "the retry died with its socket")
	check_eq(reported().conversationCursor, T)
	answer_run({"c1": [12, T + 10], "c2": [7, T + 20]})
	check_eq(repair_count(), 1, "nothing is owed in c2")
	check_repair(0, "c1", 11, 12)
	answer_repair(0, 11, 12)
	check_eq(conversation_cursor(), T + 20)
	check_eq(store().current.conversationCursor, T + 20)
	check_eq(trail(), ["c2:6", "c2:7", "c1:11", "c1:12"])


func test_K6_failedRepairRetriesOnSameConnection() -> void:
	start_and_sync(with_store({"c1": 3}))
	live("c1", [4, 8])
	refuse_repair(0, ImErrorCode.InternalError)
	check_eq(seqs(), [4, 8])
	check_eq(retry_delays(), [800])

	step(799)
	check_eq(repair_count(), 1, "retried too early")
	step(1)
	check_repair(1, "c1", 5, 8)
	answer_repair(1, 5, 8)
	# 8 a second time: above a hole, at least once.
	check_eq(seqs(), [4, 8, 5, 6, 7, 8])
	check_eq(sockets.size(), 1, "sockets")
	check_eq(retry_delays(), [])

	client.commit("c1", 8)
	check_eq(client.get_committed_seq("c1"), 8)
	for i in 5:
		step(150)
	check_eq(repair_count(), 2)


func test_K8_terminalRefusalSettlesLikeOversized() -> void:
	for refusal: Array in [
		[ImErrorCode.NotGroupMember, true],
		[ImErrorCode.TokenExpired, false],
		[ImErrorCode.AppDisabled, false],
		[ImErrorCode.AppSuspended, false],
		[ImErrorCode.AppDeleted, false],
	]:
		var code: int = refusal[0]
		start_and_sync(with_store({"c1": 10}, T), {"c1": [15, T + 5]})
		refuse_repair(0, code)
		client.flush_cursors()
		if refusal[1]:
			check_eq(reloads, ["c1"] as Array[String], "%d: reloads" % code)
			check_eq(client.get_delivered_seq("c1"), 15, "%d: delivered" % code)
			check_eq(client.get_committed_seq("c1"), 15, "%d: committed" % code)
			check_eq(store().seq_of("c1"), 15, "%d: stored" % code)
			check_eq(store().current.conversationCursor, T + 5, "%d: conversationCursor" % code)
		else:
			check_eq(reloads, [] as Array[String], "%d: reloads" % code)
			check_eq(client.get_delivered_seq("c1"), 10, "%d: delivered" % code)
			check_eq(client.get_committed_seq("c1"), 10, "%d: committed" % code)
			check_eq(conversation_cursor(), T, "%d: conversationCursor" % code)
			check_eq(store().saves.size(), 0, "%d: writes" % code)
		check_eq(retry_delays(), [], "%d: retries waiting" % code)
		step(150)
		step(5000)
		check_eq(repair_count(), 1, "%d: repairs" % code)
		check_eq(delivered.size(), 0)
		client.disconnect_from_server()


func test_K10_failedResumeRepairRetriesOnSameConnection() -> void:
	start_and_sync(with_store({"c1": 10}, T), {"c1": [15, T + 5]})
	refuse_repair(0, ImErrorCode.ServiceUnavailable)
	check_eq(client.get_delivered_seq("c1"), 10, "the hole is entirely above delivered")
	step(1000)
	check_repair(1, "c1", 11, 15)
	answer_repair(1, 11, 15)
	check_eq(seqs(), [11, 12, 13, 14, 15])
	check_eq(sockets.size(), 1, "sockets")
	client.flush_cursors()
	check_eq(conversation_cursor(), T, "the run that failed is over; the next one moves it")

	reconnect()
	check_eq(reported().conversationCursor, T)
	answer_run({"c1": [15, T + 5]})
	check_eq(conversation_cursor(), T + 5)
	check_eq(repair_count(), 0, "nothing is owed")
	check_eq(delivered.size(), 5)


func test_C_a_failure_on_page_one_holds_the_cursor_even_when_page_two_settles() -> void:
	start_and_sync(with_store({"c1": 10, "c2": 5}, T), {"c1": [12, T + 30]},
			{"hasMore": true, "nextCursor": "p2"})
	refuse_repair(0, ImErrorCode.Timeout)
	check_eq(requests("conn.sync").size(), 2)
	answer_run({"c2": [7, T + 20]})
	answer_repair(1, 6, 7)
	check_eq(seqs("c2"), [6, 7])
	check_eq(conversation_cursor(), T)

	reconnect()
	check_eq(reported().conversationCursor, T)
	answer_run({"c1": [12, T + 30], "c2": [7, T + 20]})
	answer_repair(0, 11, 12)
	check_eq(conversation_cursor(), T + 30)
	check_eq(trail(), ["c2:6", "c2:7", "c1:11", "c1:12"])


func test_C_a_held_repair_is_taken_over_by_the_next_run() -> void:
	start_and_sync(with_store({"c1": 10}, T), {"c1": [15, T + 5]})
	refuse_repair(0, ImErrorCode.AppDisabled)
	live("c1", [16])
	# 16 reveals 11..15 once more; that is refused as well.
	refuse_repair(1, ImErrorCode.AppDisabled)
	check_eq(seqs(), [16])
	client.commit("c1", 16)
	check_eq(client.get_committed_seq("c1"), 10)

	reconnect()
	check_eq(reported().convSeqs, {"c1": 10})
	answer_run({"c1": [16, T + 6]})
	check_repair(0, "c1", 11, 16)
	answer_repair(0, 11, 16)
	check_eq(client.get_committed_seq("c1"), 16)
	check_eq(reloads.size(), 0)
	check_once([11, 12, 13, 14, 15])


func test_D_a_retry_never_fires_on_the_next_connection() -> void:
	start_and_sync(with_store({"c1": 3}))
	live("c1", [8])
	refuse_repair(0, ImErrorCode.InternalError)
	check_eq(retry_delays().size(), 1)
	reconnect()
	check_eq(retry_delays(), [])
	answer_run({"c1": 8})
	check_repair(0, "c1", 4, 8)
	step(100)
	answer_repair(0, 4, 8)
	step(1000)
	check_eq(repair_count(), 1, "a stale retry ran on the new socket")
	check_once([4, 5, 6, 7])


func test_D_a_retry_whose_request_dies_with_the_socket_is_not_armed_again() -> void:
	start_and_sync(with_store({"c1": 3}))
	live("c1", [8])
	refuse_repair(0, ImErrorCode.InternalError)
	step(1000)
	check_eq(repair_count(), 2)
	reconnect()
	check_eq(retry_delays(), [])
	check_eq(client._delivery._retries.size(), 0)


func test_D_two_failed_repairs_in_one_conversation_share_one_retry() -> void:
	start_and_sync(with_store({"c1": 4}))
	live("c1", [8])
	refuse_repair(0, ImErrorCode.InternalError)
	live("c1", [12])
	check_repair(1, "c1", 9, 11)
	refuse_repair(1, ImErrorCode.RateLimited)
	check_eq(retry_delays().size(), 1)
	client.commit("c1", 12)
	check_eq(client.get_committed_seq("c1"), 4)

	step(1000)
	check_repair(2, "c1", 5, 12)
	answer_repair(2, 5, 12)
	check_eq(client.get_committed_seq("c1"), 12)
	check_eq(retry_delays(), [])
	check_once([5, 6, 7, 9, 10, 11])


func test_D_a_retry_that_fails_waits_twice_as_long_and_a_later_success_lands_the_held_commit() -> void:
	start_and_sync(with_store({"c1": 3}))
	live("c1", [6])
	refuse_repair(0, ImErrorCode.InternalError)
	client.commit("c1", 6)
	step(1000)
	refuse_repair(1, ImErrorCode.Timeout)
	check_eq(retry_delays(), [1600])
	step(1599)
	check_eq(repair_count(), 2)
	step(1)
	answer_repair(2, 4, 6)
	check_eq(client.get_committed_seq("c1"), 6)
	check_eq(store().seq_of("c1"), 6)


func test_D_a_terminal_refusal_of_the_retry_ends_it() -> void:
	start_and_sync(with_store({"c1": 3}))
	live("c1", [8])
	refuse_repair(0, ImErrorCode.InternalError)
	step(1000)
	refuse_repair(1, ImErrorCode.NotGroupMember)
	check_eq(reloads.size(), 1)
	check_eq(client.get_committed_seq("c1"), 8)
	check_eq(retry_delays(), [])
	step(5000)
	check_eq(repair_count(), 2)


func test_D_a_retry_after_a_failed_second_page_continues_from_the_mark() -> void:
	start_and_sync(with_store({"c1": 10}), {"c1": 30})
	answer_repair(0, 11, 15, {"hasMore": true})
	refuse_repair(1, ImErrorCode.InternalError)
	step(1000)
	check_repair(2, "c1", 16, 30)
	answer_repair(2, 16, 30)
	check_eq(seqs(), range(11, 31))


func test_D_a_first_sight_conversation_is_retried_from_where_it_was_adopted() -> void:
	start_and_sync(with_store())
	live("c1", [301])
	check_eq(client.get_committed_seq("c1"), 300)
	live("c1", [304])
	refuse_repair(0, ImErrorCode.InternalError)
	step(1000)
	check_repair(1, "c1", 302, 304)
	answer_repair(1, 302, 304)
	check_eq(seqs(), [301, 304, 302, 303, 304])


func test_D_disconnecting_leaves_no_timer_behind() -> void:
	for flush_first in [false, true]:
		start_and_sync(with_store({"c1": 3}))
		live("c1", [8])
		refuse_repair(0, ImErrorCode.InternalError)
		check_eq(retry_delays().size(), 1)
		if flush_first:
			client.flush_cursors()
		client.disconnect_from_server()
		check_eq(client._connection.get_timers().pending_count(), 0, "timers left")


func test_D_on_the_real_clock_a_retry_comes_after_about_a_second() -> void:
	var made := with_store({"c1": 3})
	made.clock = Callable()
	made.request_timeout_ms = 5000
	start_and_sync(made)
	live("c1", [6])
	refuse_repair(0, ImErrorCode.InternalError)
	var failed_at := Time.get_ticks_msec()
	while repair_count() < 2 and Time.get_ticks_msec() - failed_at < 5000:
		await (Engine.get_main_loop() as SceneTree).process_frame
		step()
	var waited := Time.get_ticks_msec() - failed_at
	check(waited >= 700 and waited < 5000, "waited %d ms" % waited)
	answer_repair(1, 4, 6)
	check_eq(delivered.size(), 4)


func test_reports_once_when_the_backoff_reaches_its_ceiling_and_keeps_trying() -> void:
	start_and_sync(with_store({"c1": 3}))
	live("c1", [6])
	refuse_repair(0, ImErrorCode.InternalError)
	for attempt in range(1, 6):
		check_eq(errors_about("still missing").size(), 0, "reported before attempt %d" % attempt)
		step(retry_delays()[0])
		refuse_repair(attempt, ImErrorCode.RateLimited)
	check_eq(retry_delays(), [24000])
	var reports := errors_about("still missing")
	check_eq(reports.size(), 1)
	check_eq(reports[0].code, ImErrorCode.RateLimited, "the code of the last failure")
	check(reports[0].message.contains("c1"), "names the conversation")

	for attempt in [6, 7]:
		# The heartbeat falls due meanwhile and has to be answered.
		for i in 24:
			step(1000)
			if not socket().requests_to("conn.heartbeat").is_empty():
				socket().reply_latest("conn.heartbeat", {})
				step()
		refuse_repair(attempt, ImErrorCode.InternalError)
	check_eq(errors_about("still missing").size(), 1, "once per retry, not every 30 s")
	check_eq(retry_delays(), [24000])


func test_P1_commitBeforeConnectForUnrecordedConversationIsKept() -> void:
	create(with_store())
	client.commit("c1", 50)
	client.connect_to_server()
	accept()
	check_eq(reported().convSeqs, {"c1": 50})
	answer_run({"c1": 80})
	check_repair(0, "c1", 51, 80)
	answer_repair(0, 51, 80)
	check_eq(seqs(), range(51, 81))
	check_eq(client.get_committed_seq("c1"), 50, "nothing was adopted over it")


func test_P2_ownSendHoleRetriedOnSameConnection() -> void:
	const K := 20
	start_and_sync(with_store({"c1": K}))
	send("c1", K + 3)
	client.commit("c1", K + 3)
	refuse_repair(0, ImErrorCode.ServiceUnavailable)
	check_eq(client.get_delivered_seq("c1"), K + 3)
	check_eq(client.get_committed_seq("c1"), K, "held over the hole")
	live("c1", [K + 4])

	step(1000)
	check_repair(1, "c1", K + 1, K + 4)
	answer_repair(1, K + 1, K + 4)
	check_eq(client.get_committed_seq("c1"), K + 3)
	check_once([K + 1, K + 2])
	check_eq(sockets.size(), 1, "sockets")
	check_eq(retry_delays(), [])


func test_P3_terminalRetryLandsHeldCommitAboveFailedToSeq() -> void:
	start_and_sync(with_store({"c1": 4}))
	live("c1", [8])
	refuse_repair(0, ImErrorCode.Timeout)
	live("c1", [9, 10])
	client.commit("c1", 10)
	check_eq(client.get_committed_seq("c1"), 4)
	step(1000)
	check_repair(1, "c1", 5, 10)
	refuse_repair(1, ImErrorCode.NotGroupMember)
	check_eq(reloads, ["c1"] as Array[String])
	check_eq(client.get_committed_seq("c1"), 10)
	check_eq(retry_delays(), [])


func test_P4_reconnectDuringResumeRepair() -> void:
	var owed := {"c1": [15, T + 1], "c2": [25, T + 2]}
	start_and_sync(with_store({"c1": 10, "c2": 20}, T), owed)
	check_eq(repair_count(), 1)
	reconnect()
	check_eq(conversation_cursor(), T, "the interrupted run moved nothing")
	answer_run(owed)
	answer_repair(0, 11, 15)
	check_eq(conversation_cursor(), T)
	answer_repair(1, 21, 25)
	check_eq(conversation_cursor(), T + 2)
	check_eq(seqs("c1"), [11, 12, 13, 14, 15])
	check_eq(seqs("c2"), [21, 22, 23, 24, 25])
	check_eq(retry_delays(), [])


func test_P5_oversizedLiveJumpWhileRetryArmed() -> void:
	start_and_sync(with_store({"c1": 4}))
	live("c1", [8])
	refuse_repair(0, ImErrorCode.InternalError)
	client.commit("c1", 8)
	live("c1", [700])
	check_eq(seqs(), [8, 700])
	check_eq(reloads, ["c1"] as Array[String])
	check_eq(client.get_committed_seq("c1"), 699)
	step(1000)
	check_eq(repair_count(), 1, "the retry found nothing owed")
	check_eq(client._delivery._retries.size(), 0)


func test_P6_repairRefusedWithAppSuspendedIsHeld() -> void:
	for code in [ImErrorCode.AppSuspended, ImErrorCode.AppDeleted]:
		start_and_sync(with_store({"c1": 10}, T), {"c1": [15, T + 1]})
		refuse_repair(0, code)
		check_eq(reloads.size(), 0, "%d: reloads" % code)
		check_eq(client.get_committed_seq("c1"), 10, "%d: committed" % code)
		check_eq(conversation_cursor(), T, "%d: conversationCursor" % code)
		check_eq(retry_delays(), [], "%d: retries" % code)
		reconnect()
		answer_run({"c1": [15, T + 1]})
		check_repair(0, "c1", 11, 15)
		answer_repair(0, 11, 15)
		check_eq(delivered.size(), 5)
		client.disconnect_from_server()


func test_P7_allHiddenPageWithHasMoreContinues() -> void:
	var made := with_store({"c1": 10}, T)
	made.max_auto_repair_seq = 1000
	start_and_sync(made, {"c1": [700, T + 1]})
	check_eq(requests("msg.sync")[0].body.limit, 500)
	answer_repair(0, 1, 0, {"hasMore": true, "maxSeq": 700})
	check_repair(1, "c1", 511, 700)
	answer_repair(1, 511, 700)
	check_eq(delivered.size(), 190)
	check_eq(conversation_cursor(), T + 1)
	client.commit("c1", 700)
	check_eq(client.get_committed_seq("c1"), 700, "the mark crossed the hidden stretch")


func test_P8_failedAdoptionWriteIsRetried() -> void:
	var made := with_store()
	made.cursor_flush_interval_ms = 20
	start_and_sync(made)
	store().failures = 1
	store().fail_only_with = "c1"
	live("c1", [301])
	check_eq(seqs(), [301])
	check_eq(errors_about("could not save").size(), 1)
	check_eq(store().seq_of("c1"), -1)
	step(20)
	check_eq(store().seq_of("c1"), 300, "nothing else wrote, and the entry still arrived")


func test_P8_write_retries_double_to_thirty_seconds_and_start_over_after_a_success() -> void:
	start_and_sync(with_store({"c1": 1}))
	var timers := client._connection.get_timers()
	var next_write := func() -> int:
		return timers._entries[client._delivery.get_cursors()._write_timer][0] - clock.now
	store().failures = 7
	live("c1", [2])
	client.commit("c1", 2)
	var waits := []
	for i in 7:
		waits.append(next_write.call())
		# Not through step(): the heartbeat would time out.
		client.flush_cursors()
	check_eq(waits, [1000, 2000, 4000, 8000, 16000, 30000, 30000])
	check_eq(store().seq_of("c1"), 2)
	check_eq(client._delivery.get_cursors()._write_timer, 0)

	store().failures = 1
	live("c1", [3])
	client.commit("c1", 3)
	check_eq(next_write.call(), 1000)


func test_P9_commitBeforeLoadDoesNotClobberStore() -> void:
	var made := with_store({"c2": 10})
	made.cursor_store.hold_load = true
	create(made)
	client.commit("c1", 50)
	step(5000)
	client.connect_to_server()
	step(5000)
	client.commit("c3", 7)
	client.flush_cursors()
	step(5000)
	check_eq(store().attempts.size(), 0, "writes before the load has finished")

	store().load_released.emit()
	accept()
	check_eq(reported().convSeqs, {"c1": 50, "c3": 7, "c2": 10})
	check(store().saves.size() >= 1, "the merged state was not written")
	check(store().attempts.all(func(s: Dictionary) -> bool: return s.convSeqs.get("c2") == 10),
			"a write lacked c2")
	check_eq(store().seq_of("c1"), 50)


func test_P10_disposedClientStopsWriteRetries() -> void:
	var made := with_store()
	made.cursor_flush_interval_ms = 50
	start_and_sync(made)
	live("c1", [301, 302])
	check_eq(store().seq_of("c1"), 300)
	client.commit("c1", 302)
	store().failures = 1
	client.disconnect_from_server()
	var errors_of_a := errors
	check_eq(errors_of_a.size(), 1)

	var made_b := options()
	made_b.cursor_store = store()
	start_and_sync(made_b)
	live("c9", [100])
	check_eq(store().current.convSeqs, {"c1": 300, "c9": 99})
	for i in 20:
		step(100)
	check(store().attempts.filter(func(s: Dictionary) -> bool:
		return s.convSeqs.get("c1") == 302).size() == 1, "the closed client wrote again")
	check_eq(store().current.convSeqs, {"c1": 300, "c9": 99})
	check_eq(errors_of_a.size(), 1)


func test_P10_a_closed_client_that_lingers_and_is_freed_later_does_not_write_either() -> void:
	start_and_sync(with_store())
	live("c1", [301, 302])
	client.commit("c1", 302)
	store().failures = 1
	live("c1", [303])
	client.commit("c1", 303)
	var a := client
	store().failures = 1
	a.disconnect_from_server()

	var made_b := options()
	made_b.cursor_store = store()
	start_and_sync(made_b)
	live("c9", [100])
	a.disconnect_from_server()
	a.notification(Node.NOTIFICATION_APPLICATION_FOCUS_OUT)
	_clients.erase(a)
	a.free()
	check_eq(store().current.convSeqs, {"c1": 302, "c9": 99})


func test_P10_a_write_that_fails_after_the_disconnect_is_not_retried_either() -> void:
	start_and_sync(with_store({"c1": 1}))
	live("c1", [2])
	store().hold_saves = true
	client.commit("c1", 2)
	client.disconnect_from_server()
	store().failures = 1
	store().save_released.emit()
	check_eq(errors_about("could not save").size(), 1)
	# The write disconnect asked for: attempted once, on its own.
	check_eq(store().attempts.size(), 2)
	store().failures = 1
	store().save_released.emit()
	for i in 5:
		step(1000)
	check_eq(store().attempts.size(), 2)
	check_eq(client._connection.get_timers().pending_count(), 0)

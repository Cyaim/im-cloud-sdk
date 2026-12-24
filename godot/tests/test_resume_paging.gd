extends "support/delivery_test_case.gd"
## Ported from typescript/test/resume-paging.test.ts. `conn.sync` returns pages, newest conversation
## first, so the position taken from the first page alone would hide all the others for good
## (CONTRACT §5.6).

const MORE := {"hasMore": true, "nextCursor": "p2"}


func test_reads_every_page_and_repairs_from_each() -> void:
	start(with_store({"c1": 10, "c2": 20, "c3": 30}, 1))
	check(not reported().has("cursor"), "the first page names no cursor")
	answer_run({"c1": [12, 3000]}, MORE)
	answer_repair(0, 11, 12)
	check_eq(reported().cursor, "p2")
	answer_run({"c2": [22, 2000]}, {"hasMore": true, "nextCursor": "p3"})
	answer_repair(1, 21, 22)
	check_eq(reported().cursor, "p3")
	answer_run({"c3": [32, 1000]})
	check_eq(requests("msg.sync").map(func(r: Dictionary) -> String: return r.body.conversationId),
			["c1", "c2", "c3"])


func test_a_short_page_is_not_the_last() -> void:
	start(with_store({"c9": 5}))
	check_eq(reported().limit, 200)
	answer_run({"c9": [5, 9000]}, MORE)
	check_eq(requests("conn.sync").size(), 2)


func test_moves_the_conversation_cursor_to_the_newest_of_the_whole_run() -> void:
	start(with_store())
	answer_run({"c1": [1, 3000]}, MORE)
	check_eq(conversation_cursor(), 0, "moved before the run was complete")
	answer_run({"c2": [1, 2000]})
	check_eq(conversation_cursor(), 3000)
	check_eq(store().current.conversationCursor, 3000)


func test_an_interrupted_run_leaves_the_conversation_cursor() -> void:
	start(with_store())
	answer_run({"c1": [1, 3000]}, MORE)
	refuse_run(ImErrorCode.InternalError)
	check_eq(conversation_cursor(), 0)
	check_eq(store().seq_of("c1"), 1, "the adoption was written")
	check_eq(store().current.conversationCursor, 0)


func test_more_without_a_cursor_does_not_complete_the_run() -> void:
	start_and_sync(with_store(), {"c1": [1, 3000]}, {"hasMore": true})
	check_eq(errors_about("no nextCursor").size(), 1)
	check_eq(conversation_cursor(), 0)


func test_each_page_reports_what_the_pages_before_adopted() -> void:
	start(with_store())
	check_eq(reported().convSeqs, {})
	answer_run({"c1": [77, 3000]}, MORE)
	check_eq(reported().convSeqs, {"c1": 77})


func test_a_run_that_was_waiting_for_the_store_does_not_go_on_after_a_reconnect() -> void:
	start(with_store())
	store().hold_saves = true
	answer_run({"c1": [5, 3000]}, MORE)
	reconnect()
	store().hold_saves = false
	store().save_released.emit()
	check_eq(requests("conn.sync").size(), 1, "only the new run asks on the new connection")
	check(not reported().has("cursor"), "the old run went on")
	answer_run({"c1": [5, 3000]})
	check_eq(conversation_cursor(), 3000)

extends "support/delivery_test_case.gd"
## Ported from typescript/test/repair-paging.test.ts. `msg.sync` returns at most 500 messages, and says
## hasMore before it takes out the ones hidden from this user (CONTRACT §5.9).


func test_asks_until_there_is_no_more() -> void:
	var made := with_store({"c1": 100})
	made.max_auto_repair_seq = 2000
	start_and_sync(made, {"c1": 1300})
	check_repair(0, "c1", 101, 1300)
	answer_repair(0, 101, 600, {"hasMore": true})
	check_repair(1, "c1", 601, 1300)
	answer_repair(1, 601, 1100, {"hasMore": true})
	check_repair(2, "c1", 1101, 1300)
	answer_repair(2, 1101, 1300)
	check_eq(requests("msg.sync").map(func(r: Dictionary) -> int: return r.body.limit), [500, 500, 200])
	check_eq(seqs(), range(101, 1301))


func test_a_page_shorter_than_the_limit_is_not_the_end() -> void:
	start_and_sync(with_store({"c1": 0}), {"c1": 10})
	check_eq(requests("msg.sync")[0].body.limit, 10)
	answer_repair(0, 1, 2, {"hasMore": true})
	check_repair(1, "c1", 3, 10)
	answer_repair(1, 3, 10)
	check_eq(seqs(), range(1, 11))


func test_asks_for_a_reload_when_the_server_repeats_a_page_for_ever() -> void:
	start_and_sync(with_store({"c1": 0}), {"c1": 400})
	answer_repair(0, 1, 1, {"hasMore": true})
	answer_repair(1, 1, 1, {"hasMore": true})
	check_eq(repair_count(), 2)
	check_eq(reloads, ["c1"] as Array[String])
	check_eq(client.get_committed_seq("c1"), 400)


func test_asks_for_a_reload_after_64_pages() -> void:
	start_and_sync(with_store({"c1": 0}), {"c1": 400})
	for page in 64:
		check_eq(reloads.size(), 0)
		answer_repair(page, page + 1, page + 1, {"hasMore": true})
	check_eq(repair_count(), 64)
	check_eq(reloads, ["c1"] as Array[String])
	check_eq(client.get_committed_seq("c1"), 400)


func test_a_failed_repair_leaves_the_gap_for_later() -> void:
	start_and_sync(with_store({"c1": 100}), {"c1": 105})
	refuse_repair(0, ImErrorCode.InternalError)
	check_eq(client.get_committed_seq("c1"), 100)
	check_eq(client.get_delivered_seq("c1"), 100)

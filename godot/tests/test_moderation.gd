extends "support/api_test_case.gd"
## Ported from typescript/test/moderation.test.ts, 5 tests.


func test_sends_what_was_filled_in() -> void:
	open()
	var report := {"targetUserId": "bob", "category": "harassment", "note": "threats"}
	begin(client.moderation.report, [report.duplicate()])
	check_eq(body("moderation.report"), report)


func test_quotes_the_message_id() -> void:
	open()
	begin(client.moderation.report, [{"targetUserId": "bob", "messageId": BIG}])
	check(raw("moderation.report").contains('"messageId":"%s"' % BIG), raw("moderation.report"))


func test_omits_the_message_id_for_an_account() -> void:
	open()
	begin(client.moderation.report, [{"targetUserId": "bob"}])
	check_eq(body("moderation.report"), {"targetUserId": "bob"})


func test_returns_the_receipt() -> void:
	open()
	var receipt := {"reportId": "rp_9f2c", "createdAt": 1755000000000}
	check_eq(round_trip(client.moderation.report, [{"targetUserId": "bob", "category": "spam"}],
			"moderation.report", {"targetUserId": "bob", "category": "spam"}, receipt), receipt)


func test_reports_a_refusal() -> void:
	open()
	var pending := begin(client.moderation.report, [{"targetUserId": "alice"}])
	refuse("moderation.report", 1001, "a user cannot report themselves", "trace-4")
	check_refused(pending, 1001, "moderation.report", false, "trace-4")

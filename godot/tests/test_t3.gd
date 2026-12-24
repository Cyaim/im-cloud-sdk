extends "support/api_test_case.gd"
## Ported from typescript/test/t3.test.ts, 16 tests, of which one is a loop over the fifteen
## acknowledgements. That SetRoleRequest does not compile with the role Owner has no equivalent.

const PINNED := {"conversationId": "g_team", "messageId": BIG}
const OURS := {"conversationId": "s_alice_bob", "messageId": BIG}

## target -> the request, which is also the body
const ACKNOWLEDGED := {
	"msg.pin": PINNED, "msg.unpin": PINNED, "msg.favourite": OURS, "msg.unfavourite": OURS, "msg.burn": OURS,
	"friend.setRemark": {"userId": "bob", "remark": "Bob (finance)", "tags": ["work", "vip"]},
	"user.setStatus": {"status": "in a meeting"},
	"conv.markUnread": {"conversationId": "s_alice_bob", "unread": false},
	"group.transfer": {"groupId": "team", "newOwnerId": "u7"},
	"group.handleApplication": {"groupId": "team", "applicantId": "u9", "accept": false, "reason": "full"},
	"group.setRole": {"groupId": "team", "userId": "u7", "role": 2},
	"group.mute": {"groupId": "team", "mute": true, "untilMs": 1758499200000},
	"group.muteMember": {"groupId": "team", "userId": "u7", "untilMs": 1758499200000},
	"group.setNickname": {"groupId": "team", "nickname": "Al"},
	"group.announcement": {"groupId": "team", "announcement": "Standup moves to 10:00"},
}


static func stored(id: String, seq: int, more := {}) -> Dictionary:
	return {"appId": "demo", "conversationId": "g_team", "conversationType": 2, "seq": seq, "messageId": id,
			"senderId": "bob", "contentType": 1, "content": {"text": "invoice %d" % seq},
			"sendTime": 1756684800000, "createTime": 1756684800000}.merged(more)


func test_covers_fifteen_acknowledgements() -> void:
	check_eq(ACKNOWLEDGED.size(), 15)


func test_each_sends_exactly_its_body_and_returns_nothing() -> void:
	open()
	for target: String in ACKNOWLEDGED:
		var request: Dictionary = ACKNOWLEDGED[target]
		check_eq(round_trip(method_for(target), [request.duplicate()], target, request), null, target)


func test_quotes_every_message_id() -> void:
	open()
	for target: String in ["msg.pin", "msg.unpin", "msg.favourite", "msg.unfavourite", "msg.burn"]:
		begin(method_for(target), [ACKNOWLEDGED[target]])
		check(raw(target).contains('"messageId":"%s"' % BIG), raw(target))


func test_leaves_out_what_the_caller_left_out() -> void:
	open()
	round_trip(client.conv.mark_unread, [{"conversationId": "c1"}], "conv.markUnread", {"conversationId": "c1"})
	round_trip(client.group.mute, [{"groupId": "team"}], "group.mute", {"groupId": "team"})
	round_trip(client.friend.set_remark, [{"userId": "bob"}], "friend.setRemark", {"userId": "bob"})
	round_trip(client.user.set_status, [{}], "user.setStatus", {})


func test_sends_the_role_as_an_integer() -> void:
	open()
	begin(client.group.set_role, [{"groupId": "team", "userId": "u7", "role": ImEnums.GroupRole.Member}])
	check(raw("group.setRole").contains('"role":1}'), raw("group.setRole"))


func test_reports_a_refusal() -> void:
	open()
	var pending := begin(client.msg.pin, [PINNED])
	refuse("msg.pin", 1006, "this conversation already has 20 pinned messages", "trace-pin")
	check_refused(pending, 1006, "msg.pin", false, "trace-pin")


func test_pins_is_a_plain_array() -> void:
	open()
	var pins := [{"messageId": BIG, "seq": 42, "pinnedBy": "alice", "pinnedAt": 1758412790000,
			"brief": {"messageId": BIG, "seq": 42, "digest": "[Image]", "recalled": false}}]
	check_eq(round_trip(client.msg.pins, [{"conversationId": "g_team"}], "msg.pins",
			{"conversationId": "g_team"}, pins), pins)


func test_favourites_called_bare_returns_the_page_whole() -> void:
	open()
	var recalled := stored(BIG, 7, {"recalled": {"operatorId": "bob", "recallTime": 1, "byAdmin": false}})
	var page := {"items": [recalled], "nextCursor": "fav:2", "hasMore": true}
	check_eq(round_trip(client.msg.favourites, [], "msg.favourites", {}, page), page)


func test_favourites_passes_the_cursor_and_limit() -> void:
	open()
	round_trip(client.msg.favourites, [{"cursor": "fav:2", "limit": 50}], "msg.favourites",
			{"cursor": "fav:2", "limit": 50}, {"items": [], "hasMore": false})


func test_search_sends_every_filter() -> void:
	open()
	var filters := {"keyword": "invoice", "conversationId": "g_team", "contentTypes": [1, 5], "senderId": "bob",
			"startTime": 1756684800000, "endTime": 1759276800000, "limit": 20}
	var page := {"items": [stored(BIG, 9)], "nextCursor": "search:2", "hasMore": true}
	check_eq(round_trip(client.msg.search, [filters.duplicate()], "msg.search", filters, page), page)
	check(raw("msg.search").contains('"contentTypes":[1,5]'), raw("msg.search"))


func test_search_failures_say_whether_to_retry() -> void:
	open()
	for row: Array in [[1203, false], [1003, true]]:
		var pending := begin(client.msg.search, [{"keyword": "invoice"}])
		refuse("msg.search", row[0])
		check_refused(pending, row[0], "msg.search", row[1])


func test_search_reports_an_index_timeout_as_a_retryable_1000() -> void:
	open()
	var pending := begin(client.msg.search, [{"keyword": "invoice"}])
	socket().deliver({"id": socket().requests_to("msg.search").back().id, "target": "msg.search", "status": 1,
			"body": {"code": 1000, "message": "internal error", "traceId": "trace-search", "serverTime": 1}})
	step()
	check_refused(pending, 1000, "msg.search", true, "trace-search")


func test_receipt_detail_returns_the_receipt() -> void:
	open()
	var receipt := {"appId": "demo", "conversationId": "g_team", "messageId": BIG, "readUserIds": ["u2"],
			"readCount": 1, "totalCount": 8, "updatedAt": 1758412790000}
	check_eq(round_trip(client.msg.receipt_detail, [PINNED], "msg.receiptDetail", PINNED, receipt), receipt)


func test_receipt_detail_reports_1410() -> void:
	open()
	var pending := begin(client.msg.receipt_detail, [PINNED])
	refuse("msg.receiptDetail", 1410)
	check_refused(pending, 1410, "msg.receiptDetail")


func test_application_list_called_bare_lists_every_group() -> void:
	open()
	var page := {"items": [
		{"groupId": "team", "applicantId": "u9", "inviterId": "u3", "status": 0},
		{"groupId": "ops", "applicantId": "u5", "status": 2, "handledAt": 1758412650000},
		{"groupId": "ops", "applicantId": "u6", "status": 7},
	], "hasMore": false}
	check_eq(round_trip(client.group.application_list, [], "group.applicationList", {"groupId": ""}, page), page,
			"an unknown status is kept")


func test_application_list_passes_everything_through() -> void:
	open()
	var request := {"groupId": "team", "cursor": "app:2", "limit": 100}
	round_trip(client.group.application_list, [request.duplicate()], "group.applicationList", request,
			{"items": [], "hasMore": false})

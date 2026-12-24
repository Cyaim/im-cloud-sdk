extends "support/api_test_case.gd"
## Ported from typescript/test/room.test.ts, 23 tests. The three about messages without a seq that need no
## room are in test_gap_repair.gd as well.

const UNTIL := 1761103600000
const ROOM := {
	"appId": "demo", "roomId": "lobby", "name": "Friday launch", "avatar": "rooms/lobby.png",
	"ownerId": "alice", "admins": ["carol"], "maxOnline": 5000, "historyBufferSize": 20,
	"rateLimitPerSecond": 150, "muteAll": true, "destroyed": false, "createdAt": 1761000000000,
	"extensions": {"theme": "dark"},
}
const SENT := {
	"messageId": BIG, "seq": 0, "conversationId": "r_lobby", "clientMsgId": "room-1",
	"createTime": 1761100000001, "deduplicated": true, "contentModified": true,
}


static func room_message(text: String, seq: Variant = 0) -> Dictionary:
	return {
		"appId": "demo", "conversationId": "r_lobby", "conversationType": 3, "seq": seq, "messageId": BIG,
		"clientMsgId": "room-" + text, "senderId": "bob", "senderPlatform": 5, "contentType": 1,
		"content": {"text": text}, "sendTime": 1761100000000, "createTime": 1761100000001,
	}


# ------------------------------------------------------------ what is sent

func test_join_quit_and_online_count_send_the_room_id_and_nothing_else() -> void:
	open()
	for method: Callable in [client.room.join, client.room.quit, client.room.online_count]:
		begin(method, [{"roomId": "lobby"}])
	for target: String in ["room.join", "room.quit", "room.onlineCount"]:
		check_eq(body(target), {"roomId": "lobby"}, target)


func test_member_list_sends_its_cursor_and_limit_only_when_given() -> void:
	open()
	begin(client.room.member_list, [{"roomId": "lobby"}])
	begin(client.room.member_list, [{"roomId": "lobby", "cursor": "members:2", "limit": 20}])
	check_eq(body("room.memberList", 0), {"roomId": "lobby"})
	check_eq(body("room.memberList", 1), {"roomId": "lobby", "cursor": "members:2", "limit": 20})


func test_mute_is_unmute_without_until_and_room_wide_without_a_user() -> void:
	open()
	begin(client.room.mute, [{"roomId": "lobby", "userId": "bob", "untilMs": UNTIL}])
	begin(client.room.mute, [{"roomId": "lobby"}])
	check_eq(body("room.mute", 0), {"roomId": "lobby", "userId": "bob", "untilMs": UNTIL})
	check_eq(body("room.mute", 1), {"roomId": "lobby"})
	check(raw("room.mute").contains('"untilMs":1761103600000}'), "a long goes out as a bare integer")


func test_kick_names_the_room_and_the_member() -> void:
	open()
	begin(client.room.kick, [{"roomId": "lobby", "userId": "bob"}])
	check_eq(body("room.kick"), {"roomId": "lobby", "userId": "bob"})


func test_send_carries_every_message_field_untouched() -> void:
	open()
	var message := {
		"clientMsgId": "room-1", "contentType": 100, "content": {"gift": "rocket", "count": 3},
		"mentionAll": true, "mentionedUserIds": ["alice"], "options": {"priority": 0},
		"sendTime": 1761100000000, "extensions": {"combo": 7},
	}
	begin(client.room.send, [{"roomId": "lobby", "message": message}])
	check_eq(body("room.send"), {"roomId": "lobby", "message": message})


func test_send_fills_in_three_fields_and_leaves_the_request_alone() -> void:
	open()
	var request := {"roomId": "lobby", "message": {"content": {"text": "hi"}}}
	begin(client.room.send, [request])
	var sent: Dictionary = body("room.send")
	check_eq(sent.keys(), ["roomId", "message"])
	var keys: Array = sent.message.keys()
	keys.sort()
	check_eq(keys, ["clientMsgId", "content", "contentType", "sendTime"])
	check(sent.message.clientMsgId is String and sent.message.clientMsgId != "", "clientMsgId")
	check_eq(sent.message.contentType, 1)
	check(sent.message.sendTime is int, "sendTime")
	check_eq(request, {"roomId": "lobby", "message": {"content": {"text": "hi"}}}, "the caller's request")


func test_send_without_a_message_goes_out_for_the_server_to_refuse() -> void:
	open()
	var pending := begin(client.room.send, [{"roomId": "lobby"}])
	check_eq(body("room.send"), {"roomId": "lobby"})
	refuse("room.send", 1001)
	check_refused(pending, 1001, "room.send")


# --------------------------------------------------------- what comes back

func test_the_samples_have_the_fields_the_server_declares() -> void:
	check_eq(ROOM.keys(), declared("ChatRoom"))
	check_eq(SENT.keys(), declared("SendMessageResult"))
	check_eq(["room", "onlineCount", "recent"], declared("RoomJoinResult"))
	check_eq(declared("RoomIdRequest"), ["roomId"])
	check_eq(declared("RoomCursorRequest"), ["roomId", "cursor", "limit"])
	check_eq(declared("RoomMuteRequest"), ["roomId", "userId", "untilMs"])
	check_eq(declared("RoomKickRequest"), ["roomId", "userId"])
	check_eq(declared("RoomSendRequest"), ["roomId", "message"])
	var types := {}
	for endpoint: Dictionary in inventory().endpoints:
		if endpoint.target.begins_with("room."):
			types[endpoint.target] = endpoint.requestType
	check_eq(types, {
		"room.join": "RoomIdRequest", "room.quit": "RoomIdRequest", "room.send": "RoomSendRequest",
		"room.onlineCount": "RoomIdRequest", "room.memberList": "RoomCursorRequest",
		"room.mute": "RoomMuteRequest", "room.kick": "RoomKickRequest",
	})


func test_join_repairs_the_numbers_and_moves_nothing() -> void:
	open()
	var before := client.get_cursor_snapshot()
	var saves := store().saves.size()
	var room := ROOM.merged({"maxOnline": "5000", "createdAt": "1761000000000"}, true)
	var joined: Dictionary = round_trip(client.room.join, [{"roomId": "lobby"}], "room.join",
			{"roomId": "lobby"}, {"room": room, "onlineCount": "1234",
			"recent": [room_message("earlier", "0"), room_message("just now")]})
	check_eq(joined.room, ROOM)
	check_eq(joined.onlineCount, 1234)
	check_eq(joined.recent, [room_message("earlier"), room_message("just now")])
	check_eq(ImRoomEvents.room_id_of(joined.recent[0]), "lobby")
	check_eq(delivered.size(), 0)
	check_eq(client.get_cursor_snapshot(), before)
	check_eq(store().saves.size(), saves)


func test_send_returns_every_field_and_records_no_cursor() -> void:
	open()
	var before := client.get_cursor_snapshot()
	var saves := store().saves.size()
	var pending := begin(client.room.send,
			[{"roomId": "lobby", "message": {"clientMsgId": "room-1", "content": {"text": "hi"}}}])
	answer("room.send", SENT.merged({"seq": "0", "createTime": "1761100000001"}, true))
	check_eq(settled(pending), SENT)
	check_eq(client.get_cursor_snapshot(), before)
	check_eq(store().saves.size(), saves)


func test_send_records_no_cursor_even_for_a_seq() -> void:
	open()
	var pending := begin(client.room.send, [{"roomId": "lobby", "message": {"content": {"text": "hi"}}}])
	answer("room.send", SENT.merged({"seq": 9}, true))
	check_eq(settled(pending).seq, 9)
	check_eq(client.get_delivered_seq("r_lobby"), 0)


func test_online_count_is_a_number_quoted_or_not() -> void:
	open()
	check_eq(round_trip(client.room.online_count, [{"roomId": "lobby"}], "room.onlineCount",
			{"roomId": "lobby"}, 42), 42)
	check_eq(round_trip(client.room.online_count, [{"roomId": "lobby"}], "room.onlineCount",
			{"roomId": "lobby"}, "9007199254740"), 9007199254740)


func test_member_list_answers_a_page_of_user_ids() -> void:
	open()
	var page := {"items": ["alice", "bob"], "nextCursor": "members:2", "hasMore": true, "total": 1234}
	check_eq(round_trip(client.room.member_list, [{"roomId": "lobby", "limit": 2}], "room.memberList",
			{"roomId": "lobby", "limit": 2}, page), page)


func test_quit_mute_and_kick_return_nothing() -> void:
	open()
	check_eq(round_trip(client.room.quit, [{"roomId": "lobby"}], "room.quit", {"roomId": "lobby"}), null)
	check_eq(round_trip(client.room.mute, [{"roomId": "lobby"}], "room.mute", {"roomId": "lobby"}), null)
	check_eq(round_trip(client.room.kick, [{"roomId": "lobby", "userId": "bob"}], "room.kick",
			{"roomId": "lobby", "userId": "bob"}), null)


func test_refusals_keep_their_codes() -> void:
	open()
	var send := begin(client.room.send, [{"roomId": "lobby", "message": {"content": {"text": "hi"}}}])
	var mute := begin(client.room.mute, [{"roomId": "lobby", "userId": "alice", "untilMs": UNTIL}])
	var join := begin(client.room.join, [{"roomId": "gone"}])
	refuse("room.send", 1602, "join the room before sending to it", "trace-1602")
	refuse("room.mute", 1511, "the room owner cannot be muted", "trace-1511")
	refuse("room.join", 1600, "room not found", "trace-1600")
	check_refused(send, 1602, "room.send", false, "trace-1602")
	check_refused(mute, 1511, "room.mute", false, "trace-1511")
	check_refused(join, 1600, "room.join", false, "trace-1600")


# ------------------------------------------------------------------ events

func test_decodes_the_three_events() -> void:
	open()
	var seen := []
	client.on_room_event(seen.append)
	for pair: Array in [
		["room.muted", {"roomId": "lobby", "operatorId": "alice", "userId": "bob", "untilMs": UNTIL}],
		["room.muted", {"roomId": "lobby", "operatorId": "alice"}],
		["room.kicked", {"roomId": "lobby", "operatorId": "carol", "userId": "bob"}],
		["room.destroyed", {"roomId": "lobby", "operatorId": "tenant-ops"}],
	]:
		socket().push("evt.system", {"event": pair[0], "body": pair[1]})
	step()
	check_eq(seen, [
		{"event": "room.muted", "roomId": "lobby", "operatorId": "alice", "userId": "bob", "untilMs": UNTIL},
		{"event": "room.muted", "roomId": "lobby", "operatorId": "alice"},
		{"event": "room.kicked", "roomId": "lobby", "operatorId": "carol", "userId": "bob"},
		{"event": "room.destroyed", "roomId": "lobby", "operatorId": "tenant-ops"},
	])
	check(ImRoomEvents.is_mute_active(seen[0], UNTIL - 1), "muted")
	check(not ImRoomEvents.is_mute_active(seen[1], UNTIL - 1), "no untilMs is an unmute")
	check(not ImRoomEvents.is_mute_active(seen[0], UNTIL + 1), "a mute that has run out")
	check(not ImRoomEvents.is_mute_active(seen[2], UNTIL - 1), "a kick is not a mute")


func test_repairs_a_quoted_time_and_keeps_an_unknown_room_event() -> void:
	check_eq(ImRoomEvents.read({"event": "room.muted",
			"body": {"roomId": "lobby", "operatorId": "alice", "untilMs": str(UNTIL)}}).untilMs, UNTIL)
	check_eq(ImRoomEvents.read({"event": "room.muted",
			"body": {"roomId": "lobby", "operatorId": "alice", "userId": null, "untilMs": null}}),
			{"event": "room.muted", "roomId": "lobby", "operatorId": "alice"})
	check_eq(ImRoomEvents.read({"event": "room.renamed",
			"body": {"roomId": "lobby", "operatorId": "alice", "name": "After party"}}),
			{"event": "room.renamed", "roomId": "lobby", "operatorId": "alice", "name": "After party"})


func test_ignores_what_is_not_a_room_event() -> void:
	for data: Variant in [
		null,
		{"event": "device.logRequest", "body": {"requestId": "r1", "roomId": "lobby"}},
		{"event": "roomy", "body": {"roomId": "lobby"}},
		{"event": "room.kicked"},
		{"event": "room.kicked", "body": {"roomId": ""}},
	]:
		check_eq(ImRoomEvents.read(data), null, str(data))


func test_leaves_the_device_log_request_to_its_own_handler() -> void:
	open()
	var rooms := []
	var all := []
	client.on_room_event(rooms.append)
	client.on_system(all.append)
	socket().push("evt.system", {"event": "device.logRequest", "body": {"requestId": "dl-1",
			"deviceId": "device-1", "uploadUrl": "https://upload.test", "expiresAt": 1, "maxBytes": 1000}})
	socket().push("evt.system", {"event": "room.kicked",
			"body": {"roomId": "lobby", "operatorId": "alice", "userId": "bob"}})
	step()
	check_eq([rooms.size(), all.size()], [1, 2])
	check_eq(rooms[0].event, "room.kicked")
	var lines: Array = await client.log.read()
	check(lines.any(func(line: Dictionary) -> bool:
		return line.msg.contains("dl-1") and line.msg.contains("window closed")), "the handler never saw it")


# ----------------------------------------------- never near a cursor or a gap

func test_a_room_message_asks_for_no_repair_and_moves_no_cursor() -> void:
	open()
	live("c1", [1])
	client.commit("c1", 1)
	var before := client.get_cursor_snapshot()
	var saves := store().saves.size()
	for seq: Variant in [0, "0", 0, 0]:
		socket().push("evt.message", room_message("m", seq))
	step()
	check_eq(trail(), ["c1:1", "r_lobby:0", "r_lobby:0", "r_lobby:0", "r_lobby:0"])
	check_eq(repair_count(), 0)
	check_eq(reloads, [] as Array[String])
	check_eq(client.get_cursor_snapshot(), before)
	check_eq(store().saves.size(), saves)
	live("c1", [2])
	check_eq(client.get_delivered_seq("c1"), 2)


func test_a_room_message_does_not_wait_for_a_repair() -> void:
	open()
	live("c1", [1, 4])
	check_repair(0, "c1", 2, 3)
	socket().push("evt.message", room_message("during repair"))
	step()
	check_eq(trail(), ["c1:1", "r_lobby:0"])
	answer_repair(0, 2, 3)
	check_eq(trail(), ["c1:1", "r_lobby:0", "c1:2", "c1:3", "c1:4"])
	check_eq(repair_count(), 1)


func test_a_room_is_not_reported_as_a_position_after_a_reconnect() -> void:
	open()
	socket().push("evt.message", room_message("hello"))
	step()
	client.commit("r_lobby", 0)
	reconnect()
	check(not reported().get("convSeqs", {}).has("r_lobby"), str(reported()))


func test_room_id_of_needs_the_type_and_the_prefix() -> void:
	var base := room_message("x")
	check_eq(ImRoomEvents.room_id_of(base), "lobby")
	check_eq(ImRoomEvents.room_id_of(base.merged({"conversationType": 2}, true)), "")
	check_eq(ImRoomEvents.room_id_of(base.merged({"conversationId": "g_lobby"}, true)), "")
	check_eq(ImRoomEvents.room_id_of(base.merged({"conversationId": "r_"}, true)), "")
	check_eq(ImRoomEvents.room_id_of({}), "")

extends "support/api_test_case.gd"
## Ported from typescript/test/stream.test.ts, 31 tests.

const HANDLE := {
	"streamId": "st_7f3a", "conversationId": "c_alice_bob", "startedAt": 1761100000000, "idleTimeoutSeconds": 30}
const STORED := {
	"messageId": BIG, "seq": 42, "conversationId": "c_alice_bob", "clientMsgId": "stream-1",
	"createTime": 1761100004000, "deduplicated": false, "contentModified": true,
}
const BEGIN := {
	"conversationId": "c_alice_bob", "receiverId": "bob", "groupId": "team", "clientMsgId": "stream-1",
	"contentType": 1, "placeholder": {"name": "Assistant"},
	"options": {
		"persistent": false, "updateConversation": false, "countUnread": false, "offlinePush": false,
		"pushConfig": {"title": "A", "body": "B", "sound": "ding.caf", "payload": {"deepLink": "app://x"},
				"badgeCount": false, "channelId": "im"},
		"needReceipt": true, "priority": 2, "onlineOnly": true, "noSelfSync": true, "expireIn": 5000,
		"moderationBypass": true,
	},
	"extensions": {"model": "house-7b"},
}


# ---------------------------------------------------------- the server's frames

static func frame(id: String, index: int, more := {}, conversation_id := "c1") -> Dictionary:
	return {"streamId": id, "conversationId": conversation_id, "senderId": "bot", "index": index,
			"done": false}.merged(more, true)


static func delta(id: String, index: int, text: String, conversation_id := "c1") -> Dictionary:
	return frame(id, index, {"delta": text}, conversation_id)


static func completed(id: String, index: int, message_id: Variant, seq: Variant) -> Dictionary:
	return frame(id, index, {"done": true, "messageId": message_id, "seq": seq})


static func aborted(id: String, index: int, reason: String) -> Dictionary:
	return frame(id, index, {"done": true, "abortReason": reason})


## Applies frames in order, and returns the stream after the last.
func apply(assembler: ImStreamAssembler, frames: Array) -> Dictionary:
	var stream := {}
	for each: Dictionary in frames:
		stream = assembler.apply(ImStreamEvents.read(each))
	return stream


func push(frames: Array) -> void:
	for each: Dictionary in frames:
		socket().push("evt.stream", each)
	step()


func push_finished(seq: int, text: String, id := BIG) -> void:
	socket().push("evt.message", message(seq, "c1").merged({"messageId": id, "content": {"text": text}}, true))
	step()


# ------------------------------------------------------------ what is sent

func test_begin_carries_every_field_untouched() -> void:
	open()
	begin(client.msg.stream_begin, [BEGIN])
	check_eq(body("msg.streamBegin"), BEGIN)


func test_begin_fills_in_nothing() -> void:
	open()
	begin(client.msg.stream_begin, [{"receiverId": "bob", "clientMsgId": "stream-2"}])
	check_eq(body("msg.streamBegin"), {"receiverId": "bob", "clientMsgId": "stream-2"})


func test_begin_without_a_client_msg_id_goes_out_for_the_server_to_refuse() -> void:
	open()
	var pending := begin(client.msg.stream_begin, [{"receiverId": "bob"}])
	check_eq(body("msg.streamBegin"), {"receiverId": "bob"})
	refuse("msg.streamBegin", 1001, "clientMsgId is required")
	check_refused(pending, 1001, "msg.streamBegin")


func test_append_complete_and_abort_send_their_fields_and_nothing_else() -> void:
	open()
	for pair: Array in [
		[client.msg.stream_append, "msg.streamAppend", {"streamId": "st_1", "delta": "Hel"}],
		[client.msg.stream_complete, "msg.streamComplete",
				{"streamId": "st_1", "content": {"text": "Hello."}, "extensions": {"tokens": 3}}],
		[client.msg.stream_complete, "msg.streamComplete", {"streamId": "st_1"}],
		[client.msg.stream_abort, "msg.streamAbort", {"streamId": "st_1", "reason": "timed out"}],
		[client.msg.stream_abort, "msg.streamAbort", {"streamId": "st_1"}],
	]:
		begin(pair[0], [pair[2].duplicate()])
		check_eq(body(pair[1]), pair[2], pair[1])


func test_the_writer_binds_the_calls_to_its_stream() -> void:
	open()
	var writer := ImStreamWriter.new(client.msg)
	round_trip(writer.begin, [{"receiverId": "bob", "clientMsgId": "stream-3"}], "msg.streamBegin",
			{"receiverId": "bob", "clientMsgId": "stream-3"}, HANDLE.merged({"startedAt": "1761100000000"}, true))
	check_eq(writer.handle, HANDLE)
	check_eq(writer.get_stream_id(), "st_7f3a")
	begin(writer.append, ["Hel"])
	check_eq(body("msg.streamAppend"), {"streamId": "st_7f3a", "delta": "Hel"})
	begin(writer.complete)
	check_eq(body("msg.streamComplete"), {"streamId": "st_7f3a"})
	begin(writer.complete, [{"content": {"text": "Hello."}}])
	check_eq(body("msg.streamComplete"), {"streamId": "st_7f3a", "content": {"text": "Hello."}})
	begin(writer.abort)
	check_eq(body("msg.streamAbort"), {"streamId": "st_7f3a"})
	begin(writer.abort, ["stopped"])
	check_eq(body("msg.streamAbort"), {"streamId": "st_7f3a", "reason": "stopped"})


# --------------------------------------------------------- what comes back

func test_the_samples_have_the_fields_the_server_declares() -> void:
	check_eq(HANDLE.keys(), declared("StreamHandle"))
	check_eq(STORED.keys(), declared("SendMessageResult"))
	check_eq(BEGIN.keys(), declared("BeginStreamRequest"))
	check_eq(BEGIN.options.keys(), declared("MessageOptions"))
	check_eq(BEGIN.options.pushConfig.keys(), declared("PushConfig"))
	check_eq(declared("StreamAppendRequest"), ["streamId", "delta"])
	check_eq(declared("CompleteStreamRequest"), ["streamId", "content", "extensions"])
	check_eq(declared("StreamAbortRequest"), ["streamId", "reason"])
	var types := {}
	for endpoint: Dictionary in inventory().endpoints:
		if endpoint.target.begins_with("msg.stream"):
			types[endpoint.target] = endpoint.requestType
	check_eq(types, {"msg.streamBegin": "BeginStreamRequest", "msg.streamAppend": "StreamAppendRequest",
			"msg.streamComplete": "CompleteStreamRequest", "msg.streamAbort": "StreamAbortRequest"})


func test_begin_returns_the_handle_with_its_numbers_repaired() -> void:
	open()
	var pending := begin(client.msg.stream_begin, [{"receiverId": "bob", "clientMsgId": "stream-1"}])
	answer("msg.streamBegin",
			HANDLE.merged({"startedAt": "1761100000000", "idleTimeoutSeconds": "30"}, true))
	check_eq(settled(pending), HANDLE)


func test_complete_returns_the_stored_message() -> void:
	open()
	var pending := begin(client.msg.stream_complete, [{"streamId": "st_7f3a"}])
	answer("msg.streamComplete", STORED.merged({"seq": "42", "createTime": "1761100004000"}, true))
	check_eq(settled(pending), STORED)


func test_append_and_abort_return_nothing() -> void:
	open()
	check_eq(round_trip(client.msg.stream_append, [{"streamId": "st_1", "delta": "x"}], "msg.streamAppend",
			{"streamId": "st_1", "delta": "x"}), null)
	check_eq(round_trip(client.msg.stream_abort, [{"streamId": "st_1"}], "msg.streamAbort",
			{"streamId": "st_1"}), null)


func test_refusals_keep_their_codes_and_are_not_retried() -> void:
	open()
	for row: Array in [
		[client.msg.stream_append, "msg.streamAppend", {"streamId": "st_1", "delta": "x".repeat(4097)}, 1401],
		[client.msg.stream_complete, "msg.streamComplete", {"streamId": "st_1"}, 1002],
		[client.msg.stream_abort, "msg.streamAbort", {"streamId": "st_theirs"}, 1103],
		[client.msg.stream_begin, "msg.streamBegin",
				{"conversationId": "r_lobby", "clientMsgId": "stream-9"}, 1008],
	]:
		var pending := begin(row[0], [row[2]])
		refuse(row[1], row[3], "", "trace-%d" % row[3])
		check_refused(pending, row[3], row[1], false, "trace-%d" % row[3])
		check_eq(requests(row[1]).size(), 1, "times sent")


# ---------------------------------------------------------- reading frames

func test_delivers_each_phase_with_its_fields() -> void:
	open()
	var seen := []
	client.on_stream_event(seen.append)
	push([frame("st_1", 0, {"placeholder": {"name": "Assistant"}}), delta("st_1", 1, "Hel"),
			completed("st_1", 2, BIG, 42), aborted("st_2", 1, "aborted by the producer")])
	check_eq(seen, [
		frame("st_1", 0, {"phase": "begin", "placeholder": {"name": "Assistant"}}),
		frame("st_1", 1, {"phase": "delta", "delta": "Hel"}),
		frame("st_1", 2, {"phase": "completed", "done": true, "messageId": BIG, "seq": 42}),
		frame("st_2", 1, {"phase": "aborted", "done": true, "abortReason": "aborted by the producer"}),
	])


func test_a_first_frame_without_a_placeholder_has_none() -> void:
	check_eq(ImStreamEvents.read(frame("st_1", 0)), frame("st_1", 0, {"phase": "begin"}))


func test_reads_ids_and_numbers_quoted_or_bare() -> void:
	var quoted: Dictionary = ImStreamEvents.read(completed("st_1", 0, BIG, "42").merged({"index": "3"}, true))
	check_eq([quoted.messageId, quoted.seq, quoted.index], [BIG, 42, 3])
	var bare: Dictionary = ImStreamEvents.read(completed("st_1", 3, 1234, 42))
	check_eq([bare.phase, bare.messageId], ["completed", "1234"])


func test_a_last_frame_without_a_message_id_is_an_abort() -> void:
	for more: Dictionary in [{}, {"messageId": null}, {"messageId": ""}]:
		check_eq(ImStreamEvents.read(aborted("st_1", 4, "x").merged(more)).phase, "aborted")
	var silent: Dictionary = ImStreamEvents.read(frame("st_1", 2, {"done": true}))
	check_eq(silent.phase, "aborted")
	check(not silent.has("abortReason"), "no reason was given")


func test_keeps_new_fields_and_each_phase_field_on_its_phase() -> void:
	var newer: Dictionary = ImStreamEvents.read(
			delta("st_1", 2, "lo").merged({"tokenCount": 1, "placeholder": {"stray": true}}))
	check_eq(newer.tokenCount, 1)
	check(not newer.has("placeholder"), "a delta frame carries no placeholder")


func test_is_not_a_frame_without_ids_and_a_whole_index() -> void:
	for data: Variant in [
		null, [],
		{"conversationId": "c1", "index": 0, "done": false},
		{"streamId": "", "conversationId": "c1", "index": 0, "done": false},
		{"streamId": "st_1", "index": 0, "done": false},
		{"streamId": "st_1", "conversationId": "c1", "done": false},
		{"streamId": "st_1", "conversationId": "c1", "index": 1.5, "done": false},
		{"streamId": "st_1", "conversationId": "c1", "index": "1.5", "done": false},
		{"streamId": "st_1", "conversationId": "c1", "index": -1, "done": false},
	]:
		check_eq(ImStreamEvents.read(data), null, str(data))


func test_drops_an_unreadable_frame_and_keeps_the_subscription() -> void:
	open()
	var seen := []
	var stop := client.on_stream_event(seen.append)
	push([{"conversationId": "c1"}, frame("st_1", 0)])
	check_eq(seen.size(), 1)
	stop.call()
	push([frame("st_2", 0)])
	check_eq(seen.size(), 1, "after unsubscribing")


# ----------------------------------------------- the finished message is ordinary

func test_frames_reach_no_cursor_no_repair_and_no_message() -> void:
	open()
	live("c1", [1])
	var before := client.get_cursor_snapshot()
	var saves := store().saves.size()
	push([frame("st_1", 0), delta("st_1", 1, "Hel"), delta("st_1", 3, "!"), completed("st_1", 4, BIG, 9)])
	check_eq(delivered.size(), 1)
	check_eq(repair_count(), 0)
	check_eq(reloads, [] as Array[String])
	check_eq(client.get_cursor_snapshot(), before)
	check_eq(store().saves.size(), saves)


func test_the_finished_message_goes_through_gap_repair() -> void:
	open()
	live("c1", [1])
	push([completed("st_1", 3, BIG, 3)])
	push_finished(3, "Hello!")
	check_repair(0, "c1", 2, 2)
	answer_repair(0, 2, 2)
	check_eq(trail(), ["c1:1", "c1:2", "c1:3"])
	check_eq(delivered[2].messageId, BIG)
	check_eq(client.get_delivered_seq("c1"), 3)


func test_complete_records_no_cursor_so_the_producer_gets_its_message() -> void:
	open()
	live("c1", [1])
	var pending := begin(client.msg.stream_complete, [{"streamId": "st_1"}])
	answer("msg.streamComplete", STORED.merged({"conversationId": "c1", "seq": 2}, true))
	check_eq(settled(pending).seq, 2)
	check_eq(client.get_delivered_seq("c1"), 1)
	push_finished(2, "Hello.")
	check_eq(delivered.size(), 2)
	check_eq(repair_count(), 0)
	check_eq(client.get_delivered_seq("c1"), 2)


func test_pairs_the_last_frame_and_the_message_in_either_order() -> void:
	open()
	var assembler := ImStreamAssembler.new()
	client.on_stream_event(assembler.apply)
	live("c1", [1])
	push([frame("st_1", 0), delta("st_1", 1, "Hello"), delta("st_1", 2, ", Bob."), completed("st_1", 3, BIG, 2)])
	push_finished(2, "Hello, Bob.")
	var stream := assembler.get_by_message_id(delivered[1].messageId)
	check_eq([stream.streamId, stream.status, stream.intact, stream.text],
			["st_1", "completed", true, delivered[1].content.text])

	var other := "360381357961969669"
	push([frame("st_2", 0), delta("st_2", 1, "Bye.")])
	push_finished(3, "Bye.", other)
	check_eq(assembler.get_by_message_id(other), {})
	check_eq(assembler.get_stream("st_2").status, "streaming")
	push([completed("st_2", 2, other, 3)])
	check_eq(assembler.get_stream("st_2").messageId, delivered[2].messageId)


# --------------------------------------------------------------- assembling

func test_joins_pieces_in_order() -> void:
	var a := ImStreamAssembler.new()
	var known := {"streamId": "st_1", "conversationId": "c1", "senderId": "bot", "intact": true,
			"placeholder": {"name": "Assistant"}}
	check_eq(apply(a, [frame("st_1", 0, {"placeholder": {"name": "Assistant"}})]),
			known.merged({"status": "streaming", "text": ""}))
	check_eq(apply(a, [delta("st_1", 1, "Hel"), delta("st_1", 2, "lo")]).text, "Hello")
	check_eq(apply(a, [completed("st_1", 3, BIG, 42)]),
			known.merged({"status": "completed", "text": "Hello", "messageId": BIG, "seq": 42}))


func test_places_a_late_piece_and_ignores_a_repeated_one() -> void:
	var a := ImStreamAssembler.new()
	var now := apply(a, [frame("st_1", 0), delta("st_1", 2, "B"), delta("st_1", 3, "C")])
	check_eq([now.text, now.intact], ["", false])
	now = apply(a, [delta("st_1", 1, "A")])
	check_eq([now.text, now.intact], ["ABC", true])
	check_eq(apply(a, [delta("st_1", 2, "X")]).text, "ABC", "the first copy wins")


func test_a_last_frame_that_overtakes_lets_the_rest_fill_in() -> void:
	var a := ImStreamAssembler.new()
	var now := apply(a, [frame("st_1", 0), delta("st_1", 1, "Hel"), completed("st_1", 4, BIG, 7)])
	check_eq([now.status, now.text, now.intact], ["completed", "Hel", false])
	now = apply(a, [delta("st_1", 3, "!"), delta("st_1", 2, "lo")])
	check_eq([now.text, now.intact], ["Hello!", true])
	now = apply(a, [delta("st_1", 4, "ghost")])
	check_eq([now.text, now.status], ["Hello!", "completed"])


func test_a_lost_piece_stops_the_text_for_good() -> void:
	var now := apply(ImStreamAssembler.new(), [frame("st_1", 0), delta("st_1", 1, "Hel"),
			delta("st_1", 3, "!"), completed("st_1", 4, BIG, 7)])
	check_eq([now.text, now.intact, now.messageId], ["Hel", false, BIG])


func test_joining_late_is_not_intact() -> void:
	var now := apply(ImStreamAssembler.new(), [delta("st_1", 3, "world")])
	check_eq([now.status, now.text, now.intact, now.has("placeholder")], ["streaming", "", false, false])
	now = apply(ImStreamAssembler.new(), [delta("st_2", 1, "Hi")])
	check_eq([now.text, now.intact], ["Hi", true])
	now = apply(ImStreamAssembler.new(), [completed("st_3", 5, BIG, 7)])
	check_eq([now.status, now.intact, now.messageId], ["completed", false, BIG])


func test_every_abort_has_a_reason_and_no_message() -> void:
	for reason: String in ["the model timed out", "the producer stopped sending for 30s",
			"content rejected by moderation"]:
		var now := apply(ImStreamAssembler.new(),
				[frame("st_1", 0), delta("st_1", 1, "partial"), aborted("st_1", 2, reason)])
		check_eq([now.status, now.abortReason, now.text], ["aborted", reason, "partial"])
		check(not now.has("messageId") and not now.has("seq"), "there is no message")


func test_a_stream_without_pieces_is_intact_and_empty() -> void:
	var now := apply(ImStreamAssembler.new(), [frame("st_1", 0), completed("st_1", 1, BIG, 3)])
	check_eq([now.text, now.intact], ["", true])


func test_the_first_ending_and_the_first_placeholder_count() -> void:
	var now := apply(ImStreamAssembler.new(),
			[frame("st_1", 0), completed("st_1", 1, BIG, 3), aborted("st_1", 1, "late")])
	check_eq([now.status, now.messageId, now.has("abortReason")], ["completed", BIG, false])
	now = apply(ImStreamAssembler.new(), [frame("st_1", 0, {"placeholder": {"name": "A"}}),
			delta("st_1", 1, "x"), frame("st_1", 0, {"placeholder": {"name": "B"}})])
	check_eq([now.placeholder, now.text], [{"name": "A"}, "x"])


func test_keeps_streams_apart_and_hands_out_copies() -> void:
	var a := ImStreamAssembler.new()
	apply(a, [frame("st_1", 0), frame("st_2", 0, {}, "g_team")])
	var held := apply(a, [delta("st_1", 1, "one")])
	apply(a, [delta("st_2", 1, "two", "g_team"), delta("st_1", 2, " more")])
	check_eq(held.text, "one")
	check_eq(a.get_stream("st_1").text, "one more")
	check_eq([a.get_stream("st_2").text, a.get_stream("st_2").conversationId], ["two", "g_team"])
	check_eq(a.get_streams().map(func(s: Dictionary) -> String: return s.streamId), ["st_1", "st_2"])
	a.forget("st_1")
	check_eq(a.get_stream("st_1"), {})
	a.clear()
	check_eq(a.get_streams().size(), 0)


func test_remembers_a_bounded_number_of_finished_streams() -> void:
	var a := ImStreamAssembler.new(2)
	apply(a, [frame("open", 0)])
	for id: String in ["st_1", "st_2", "st_3"]:
		apply(a, [frame(id, 0), aborted(id, 1, "done")])
	check_eq(a.get_stream("st_1"), {})
	check(not a.get_stream("st_2").is_empty() and not a.get_stream("st_3").is_empty(), "the newest two")
	check_eq(a.get_stream("open").status, "streaming")

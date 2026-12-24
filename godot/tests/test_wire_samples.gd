extends "support/api_test_case.gd"
## Keeps wire-samples/godot.json equal to what this SDK writes to the socket. The platform repository
## binds that file with the server's own binder (SdkWireSampleBindingTests). After changing a request, or
## a row of test_wire_kinds.gd, record it again and commit it:
##
##     IM_RECORD_WIRE_SAMPLES=1 godot --headless --path godot -s tests/run.gd
##
## A body is copied from the text of the frame, not encoded again, so that a 5.0 the SDK wrote is a 5.0
## the server is asked to bind.

const WireKinds := preload("test_wire_kinds.gd")

const FILE := "wire-samples/godot.json"

const COMMENT := "RECORDED by SDK/godot/tests/test_wire_samples.gd from the frames this SDK put on a fake " \
		+ "socket. Do not edit by hand; re-record with IM_RECORD_WIRE_SAMPLES=1 godot --headless --path godot " \
		+ "-s tests/run.gd (in SDK). Judged against the server's real socket binder by " \
		+ "IM.Server/tests/IM.Tests.Unit/SdkWireSampleBindingTests.cs in the platform repository."

const OMITTED_BECAUSE := {
	"RecallMessageRequest.asAdmin": "the server sets it false for every socket call",
	"PublishKeysRequest.deviceId": "the server overwrites it with the device of the connection",
	"PublishKeysRequest.platform": "the server overwrites it with the platform of the connection",
}

## What only the client itself sends, or sends differently from the method of the same name.
const OWN_TARGETS := ["conn.sync", "msg.sync", "conn.heartbeat", "push.register", "diag.logRequests"]


func test_the_committed_recording_is_what_this_sdk_sends() -> void:
	open()
	var lines := PackedStringArray()
	var writer := ImStreamWriter.new(client.msg, {"streamId": "st_1"})
	for row: Array in WireKinds.ROWS:
		var owner: Object = client
		var method: String = row[1]
		if method.contains("."):
			var space := method.get_slice(".", 0)
			owner = writer if space == "writer" else client.get(space)
			method = method.get_slice(".", 1)
		var before := socket().sent.size()
		begin(Callable(owner, method), row[2])
		check_eq(socket().sent.size(), before + 1, "frames sent by " + row[0])
		var target: String = socket().sent.back().target
		lines.append(_sample(row[0], target, socket().raw_sent[-1], JSON.stringify(row[2])))
		answer(target)

	# Another client, so another instance of this test: each holds one.
	var other: RefCounted = get_script().new()
	lines.append_array(other._sent_by_the_client_itself())
	failures.append_array(other.failures)
	other.after_each()

	var text := '{\n  "$comment": %s,\n  "sdk": "godot",\n  "omitted": {\n' % JSON.stringify(COMMENT)
	text += ",\n".join(OMITTED_BECAUSE.keys().map(func(field: String) -> String:
		return "    %s: %s" % [JSON.stringify(field), JSON.stringify(OMITTED_BECAUSE[field])]))
	text += '\n  },\n  "samples": [\n    %s\n  ]\n}\n' % ",\n    ".join(lines)
	check(JSON.parse_string(text) is Dictionary, "the recording is not JSON")

	if OS.get_environment("IM_RECORD_WIRE_SAMPLES") == "1":
		var path := ProjectSettings.globalize_path("res://").path_join("..").simplify_path().path_join(FILE)
		var file := FileAccess.open(path, FileAccess.WRITE)
		file.store_string(text)
		file.close()

	# A Windows checkout may have CRLF.
	var committed := read_sdk_file(FILE).replace("\r\n", "\n").split("\n")
	var live := text.split("\n")
	check_eq(committed.size(), live.size(), "lines of %s, which is out of date: record it again" % FILE)
	for i in mini(committed.size(), live.size()):
		check_eq(live[i], committed[i], "line %d of %s, which is out of date: record it again" % [i + 1, FILE])


## The first frame to each of OWN_TARGETS during a start that has something to catch up on.
func _sent_by_the_client_itself() -> PackedStringArray:
	create(with_store({"c1": 1}, 1))
	begin(client.push.set_token, ["fcm", "t-1"])
	client.connect_to_server()
	accept()
	answer_run({"c1": 3})
	answer_repair(0, 2, 3)
	for i in 60:
		step(1000)

	var lines := PackedStringArray()
	for target: String in OWN_TARGETS:
		var texts := []
		for each in sockets:
			texts.append_array(Array(each.raw_sent).filter(func(text: String) -> bool:
				return text.contains('"target":"%s"' % target)))
		check(not texts.is_empty(), "the client never sent " + target)
		if not texts.is_empty():
			lines.append(_sample("the client itself: " + target, target, texts[0]))
	return lines


## `given` is what the caller passed. What the SDK made up instead differs from run to run and is pinned.
func _sample(via: String, target: String, frame: String, given := "") -> String:
	var types := request_types([target])
	var start := frame.find('"body":')
	check(start > 0 and frame.ends_with("}"), "envelope of " + via)
	var body_text := frame.substr(start + 7, frame.length() - start - 8)
	if not given.contains('"clientMsgId"'):
		body_text = RegEx.create_from_string('"clientMsgId":"[^"]+"').sub(body_text, '"clientMsgId":"generated"')
	if not given.contains('"sendTime"'):
		body_text = RegEx.create_from_string('"sendTime":[0-9]+').sub(body_text, '"sendTime":1758412790000')
	return '{"target":%s,"type":%s,"via":%s,"body":%s}' % [
			JSON.stringify(target), JSON.stringify(types.get(target)), JSON.stringify(via), body_text]

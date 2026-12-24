extends "support/api_test_case.gd"
## CONTRACT §6A, and push tokens around a connect and a logout (§6.2). TypeScript has no test file for the
## first; typescript/test/push.test.ts is not ported yet beyond the two below.

const FAR := 4102444800000

var uploads := []
var status := 200


func open_with_log() -> void:
	var made := options()
	made.http = func(url: String, headers: PackedStringArray, method: int, sent: PackedByteArray) -> int:
		uploads.append([url, headers, method, sent.get_string_from_utf8()])
		return status
	start_and_sync(made)


func ask(more := {}) -> void:
	socket().push("evt.system", {"event": "device.logRequest", "body": {"requestId": "dl_1",
			"deviceId": "device-1", "uploadUrl": "https://up.test/x", "expiresAt": FAR, "maxBytes": 0}.merged(more, true)})
	step()


func test_asks_once_per_connect_and_uploads_what_is_wanted() -> void:
	open_with_log()
	check_eq(requests("diag.logRequests").size(), 1)
	client.log.info("something happened")
	answer("diag.logRequests", [{"requestId": "dl_1", "uploadUrl": "https://up.test/x", "expiresAt": FAR,
			"maxBytes": 0, "formFields": null}])
	check_eq([uploads.size(), uploads[0][0], uploads[0][2]], [1, "https://up.test/x", HTTPClient.METHOD_PUT])
	var line := RegEx.create_from_string("\\d{4}-\\d\\d-\\d\\dT\\d\\d:\\d\\d:\\d\\d\\.\\d{3}Z INFO  something happened")
	check(line.search(uploads[0][3]) != null, uploads[0][3])
	var answered: Dictionary = body("diag.logUploaded")
	check_eq([answered.requestId, answered.uploaded, answered.sizeBytes, answered.volatile],
			["dl_1", true, uploads[0][3].to_utf8_buffer().size(), true])
	check(answered.coveredFromMs is int, "coveredFromMs")
	check_eq((await client.log.read()).is_empty(), false, "cleared before the server was told")
	answer("diag.logUploaded")
	check_eq((await client.log.read()).size(), 0, "lines left after the server was told")
	ask()
	check_eq(uploads.size(), 1, "one request was answered twice")


func test_a_form_upload_puts_the_file_last() -> void:
	open_with_log()
	ask({"formFields": {"key": "logs/1", "policy": "p"}})
	check_eq(uploads[0][2], HTTPClient.METHOD_POST)
	var sent: String = uploads[0][3]
	check(sent.find('name="key"\r\n\r\nlogs/1\r\n') < sent.find('name="file"'), sent)
	check(sent.contains('name="policy"\r\n\r\np\r\n'), sent)
	var boundary: String = uploads[0][1][0].get_slice("boundary=", 1)
	check(sent.begins_with("--%s\r\n" % boundary) and sent.ends_with("\r\n--%s--\r\n" % boundary), sent)


func test_a_failed_upload_is_answered_too() -> void:
	open_with_log()
	status = 403
	ask()
	var answered: Dictionary = body("diag.logUploaded")
	check_eq([answered.uploaded, answered.detail], [false, "upload failed: status 403"])


func test_the_log_survives_an_answer_the_server_did_not_take() -> void:
	open_with_log()
	client.log.info("evidence")
	ask()
	refuse("diag.logUploaded", 1000)
	var lines: Array = await client.log.read()
	check(lines.any(func(line: Dictionary) -> bool: return line.msg == "evidence"), "the log was cleared")
	ask()
	check_eq(uploads.size(), 2, "the request can be answered again")


func test_keeps_the_newest_lines_under_the_limit() -> void:
	open_with_log()
	for i in 50:
		client.log.info("line %d" % i)
	ask({"maxBytes": 300})
	check(uploads[0][3].to_utf8_buffer().size() <= 300, "too large")
	check(uploads[0][3].contains("line 49") and not uploads[0][3].contains("line 10"), uploads[0][3])


func test_another_device_and_a_closed_window_upload_nothing() -> void:
	open_with_log()
	ask({"deviceId": "device-2"})
	ask({"expiresAt": 1})
	check_eq(uploads.size(), 0)
	check_eq(requests("diag.logUploaded").size(), 0)


func test_registers_the_push_token_on_every_connect() -> void:
	create(options())
	check((await client.push.set_token("fcm", "t-1")).ok, "remembered while offline")
	client.connect_to_server()
	accept()
	check_eq(body("push.register"), {"provider": "fcm", "token": "t-1"})
	answer("push.register")
	check(client.push.is_registered(), "registered")
	reconnect()
	check_eq(requests("push.register").size(), 1, "on the new connection")


func test_logout_unregisters_before_it_disconnects() -> void:
	open()
	begin(client.push.set_token, ["fcm", "t-1"])
	answer("push.register")
	client.logout()
	check_eq(client.get_state(), State.OPEN, "still open while unregistering")
	answer("push.unregister")
	check_eq(client.get_state(), State.CLOSED)
	check_eq(client.push.get_current_token(), "")


func test_a_tap_that_could_not_be_reported_is_no_failure() -> void:
	open()
	var pending := begin(client.push.clicked, [{"pushId": "pu_1"}])
	refuse("push.clicked", 1000)
	check(pending.result.ok, "push.clicked is statistics")

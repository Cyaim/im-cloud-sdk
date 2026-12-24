extends RefCounted
## Internal. Answers the operator's requests for this device's log (CONTRACT §6A): asked for once per
## connect, and pushed as `device.logRequest` on `evt.system` in between.

const _DiagApi := preload("im_diag_api.gd")
const _Http := preload("im_http.gd")
const _Json := preload("im_json.gd")
const _Log := preload("im_log.gd")

var _diag: _DiagApi
var _log: _Log
var _device_id: String
## See ImClientOptions.http.
var _http: Callable
## Request ids taken on. A request can arrive both ways.
var _answered := {}


func _init(diag: _DiagApi, log: _Log, device_id: String, http: Callable) -> void:
	_diag = diag
	_log = log
	_device_id = device_id
	_http = http


func check() -> void:
	var result := await _diag.log_requests()
	if not result.ok:
		_log.warn("diag.logRequests failed: %s" % (result.error if result.error else "cancelled"))
		return
	for request: Variant in result.data if result.data is Array else []:
		if request is Dictionary:
			await _fulfil(request)


func on_system_event(data: Variant) -> void:
	if not (data is Dictionary and data.get("event") == "device.logRequest" and data.get("body") is Dictionary):
		return
	# Every device of the user gets the event; one is meant.
	var device: Variant = data.body.get("deviceId")
	if device is String and device != _device_id:
		return
	await _fulfil(data.body)


func _fulfil(request: Dictionary) -> void:
	var id := _Json.as_id(request.get("requestId"))
	if id.is_empty() or _answered.has(id):
		return
	_answered[id] = true
	var expires_at := _Json.as_long(request.get("expiresAt"))
	if expires_at > 0 and Time.get_unix_time_from_system() * 1000.0 >= expires_at:
		_log.warn("device-log request %s arrived after its window closed" % id)
		return

	var lines := await _log.read()
	var body := _Log.render(lines).to_utf8_buffer()
	var max_bytes := _Json.as_long(request.get("maxBytes"))
	# The end of the log is the part worth having.
	while max_bytes > 0 and body.size() > max_bytes and not lines.is_empty():
		@warning_ignore("integer_division")
		lines = lines.slice(lines.size() - lines.size() / 2)
		body = _Log.render(lines).to_utf8_buffer()

	var status := await _upload(request, body)
	if status < 200 or status > 299:
		await _answer({"requestId": id, "uploaded": false, "sizeBytes": 0, "volatile": _log.is_volatile(),
				"detail": "upload failed: %s" % ("status %d" % status if status else "no answer")})
		return
	var told := await _answer({"requestId": id, "uploaded": true, "sizeBytes": body.size(),
			"coveredFromMs": null if lines.is_empty() else lines[0].t, "volatile": _log.is_volatile()})
	# Only now: a lost answer must not cost the evidence.
	if told:
		await _log.clear()


func _upload(request: Dictionary, body: PackedByteArray) -> int:
	var url := str(request.get("uploadUrl", ""))
	if request.get("formFields") is Dictionary:
		var form := _Http.form(request.formFields, body, "text/plain")
		return await _http.call(url, form[0], HTTPClient.METHOD_POST, form[1])
	return await _http.call(url, PackedStringArray(["Content-Type: text/plain"]), HTTPClient.METHOD_PUT, body)


func _answer(answer: Dictionary) -> bool:
	var result := await _diag.log_uploaded(answer)
	if not result.ok:
		# So that the next connect tries again.
		_answered.erase(answer.requestId)
		_log.warn("diag.logUploaded failed for %s: %s" % [
				answer.requestId, result.error if result.error else "cancelled"])
	return result.ok

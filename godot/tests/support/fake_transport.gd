extends "res://addons/cyaim_im/im_transport.gd"
## A socket the test drives: it records what was sent, replies on command and dies on command.
## Nothing it is told takes effect until the connection polls it, as with a real one.

var url := ""
var sent: Array[Dictionary] = []
var raw_sent := PackedStringArray()
## What connect_to() and send_text() answer.
var connect_error := OK
var send_error := OK
var closed_with := []
var poll_count := 0

var _ready_state := State.CONNECTING
var _next_state := State.CONNECTING
var _close_reason := ""
var _inbox := PackedStringArray()


func connect_to(p_url: String) -> Error:
	url = p_url
	return connect_error


func poll() -> void:
	poll_count += 1
	_ready_state = _next_state


func get_ready_state() -> State:
	return _ready_state


func receive() -> PackedStringArray:
	var frames := _inbox
	_inbox = PackedStringArray()
	return frames


func send_text(text: String) -> Error:
	if send_error != OK:
		return send_error
	raw_sent.append(text)
	sent.append(JSON.parse_string(text))
	return OK


## Stays in CLOSING: the worst case, a peer that never answers the close.
func close(code: int, reason: String) -> void:
	closed_with = [code, reason]
	_next_state = State.CLOSING


func get_close_reason() -> String:
	return _close_reason


# -------------------------------------------------------------- driven by tests

func accept() -> void:
	_next_state = State.OPEN


## The peer goes away. `reason` is `im-kick:{Reason}` when this was a kick.
func die(reason := "") -> void:
	_close_reason = reason
	_next_state = State.CLOSED


func deliver_text(text: String) -> void:
	_inbox.append(text)


func deliver(frame: Dictionary) -> void:
	deliver_text(JSON.stringify(frame))


func requests_to(target: String) -> Array[Dictionary]:
	return sent.filter(func(request: Dictionary) -> bool: return request.target == target)


## Answers a request in the envelope of CONTRACT §2.
func reply(request: Dictionary, data: Variant, code := 0, extra := {}) -> void:
	var body := {"code": code, "serverTime": 1, "data": data}
	body.merge(extra)
	deliver({"id": request.id, "target": request.target, "status": 0, "body": body})


func reply_latest(target: String, data: Variant) -> void:
	reply(requests_to(target).back(), data)


## A server-initiated push, which has no request waiting for it.
func push(target: String, data: Variant) -> void:
	deliver({"id": "srv-1", "target": target, "status": 0,
			"body": {"code": 0, "serverTime": 1, "data": data}})


func query() -> Dictionary:
	var fields := {}
	for pair in url.get_slice("?", 1).split("&"):
		fields[pair.get_slice("=", 0)] = pair.get_slice("=", 1).uri_decode()
	return fields

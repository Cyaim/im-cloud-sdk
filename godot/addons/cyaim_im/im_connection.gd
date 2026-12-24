class_name ImConnection
extends RefCounted
## One multiplexed WebSocket to the gateway: request pipeline, heartbeat, reconnect.
##
## Everything happens inside poll(), on the thread that calls it. Code awaiting a call resumes there
## too, before poll() returns, so calling back into this object from a listener or after an `await`
## is ordinary use. That is why the internals change their own state first and notify second.

const _Backoff := preload("im_backoff.gd")
const _Call := preload("im_call.gd")
const _CancelToken := preload("im_cancel_token.gd")
const _Code := preload("im_error_code.gd")
const _Error := preload("im_error.gd")
const _Json := preload("im_json.gd")
const _Options := preload("im_connection_options.gd")
const _PushTarget := preload("im_push_target.gd")
const _RequestOptions := preload("im_request_options.gd")
const _Result := preload("im_result.gd")
const _Sdk := preload("im_sdk.gd")
const _Timers := preload("im_timers.gd")
const _Transport := preload("im_transport.gd")
const _WebSocketTransport := preload("im_web_socket_transport.gd")

enum State { IDLE, CONNECTING, OPEN, RECONNECTING, CLOSED }

const _KICK_PREFIX := "im-kick:"
const _TOKEN_EXPIRED_KICK := "TokenExpired"

## Reasons that mean "do not come back". A reason this build does not know is not terminal, or the day
## the server adds one every deployed client would strand itself.
const _TERMINAL_KICKS: Array[String] = [
	"MultiLoginPolicy", "TokenRevoked", "UserBanned", "AppDisabled", "AdminKick",
]

## How long a socket we closed is still polled, so its close frame can leave.
const _CLOSE_LINGER_MS := 2000

## A State value.
signal state_changed(state: int)


## A request waiting for its reply.
class Pending:
	var call: _Call
	var target: String
	var timer: int
	var cancel_token: _CancelToken
	var cancel_handle: int


var _options: _Options
var _timers: _Timers
var _random: Callable
var _token: String

var _state := State.IDLE
var _transport: _Transport = null
## Bumped whenever the current socket stops being the current one. Code that waited compares it to
## find out whether the world it was working for is still there.
var _generation := 0

var _pending := {}
## target -> {handle: listener}. By handle, because Godot ignores bound arguments when it compares
## Callables and would take two listeners for one.
var _listeners := {}
var _next_handle := 1
var _open_calls: Array[_Call] = []
## [transport, deadline_ms] pairs.
var _lingering := []

var _attempt := 0
var _sequence := 0
var _stopped := false
var _heartbeat_seconds := 30
var _heartbeat_timer := 0
var _reconnect_timer := 0
var _connect_timer := 0

## One at a time: twenty requests failing 1101 together must not fetch twenty tokens.
var _reauth_call: _Call = null
## The application fetching a token, for a reauth, a reconnect or both.
var _token_fetch: _Call = null

## The kick that closed the last socket, and the reason an attempt could not begin: what a waiting
## open() reports.
var _last_kick := ""
var _start_failure := ""


func _init(options: _Options) -> void:
	_options = options
	_token = options.token
	_timers = _Timers.new(options.clock)
	_random = options.random if options.random.is_valid() else randf


func get_state() -> State:
	return _state


## The token the next handshake will carry. Moves when a reauth succeeds.
func get_current_token() -> String:
	return _token


func get_pending_count() -> int:
	return _pending.size()


## The timers this connection runs on, for the layer above to share.
func get_timers() -> _Timers:
	return _timers


## Subscribes to a server push target: `listener(frame: Dictionary)`. Returns a Callable that ends this
## subscription and no other. A listener subscribed twice is called twice.
func on(target: String, listener: Callable) -> Callable:
	if not _listeners.has(target):
		_listeners[target] = {}
	var handle := _next_handle
	_next_handle += 1
	_listeners[target][handle] = listener
	return _off.bind(target, handle)


## Opens the connection. The call settles once it is open, waiting out failed attempts and their
## retries. It fails if the connection closes first: 1100 for a terminal kick or close(), 1101 when
## the token expired and no fresh one came, 1001 when the endpoint cannot be connected to at all.
## Calling it again while connecting waits for the same outcome.
func open() -> _Call:
	var call := _Call.new()
	_stopped = false
	if _state == State.OPEN:
		call.settle(_Result.success())
		return call

	_open_calls.append(call)
	if _state != State.CONNECTING and _state != State.RECONNECTING:
		_last_kick = ""
		_start_failure = ""
		_open_socket()
	return call


## Idempotent, and safe to call from a listener.
func close() -> void:
	_stopped = true
	_clear_timers()
	_drop_socket(1000, "client-close")
	var orphans := _take_pending()
	_set_state(State.CLOSED)
	_fail(orphans, "connection closed")
	_abandon_token_fetch()


## Sends a request. The call settles with the unwrapped payload or an ImError.
##
## Issued while offline it fails at once with 1005 instead of queueing: a send delivered minutes late
## lands in a conversation that has moved on, and only the application knows whether it still matters.
func request(target: String, body: Variant = null, options: _RequestOptions = null) -> _Call:
	var call := _Call.new()
	_run_request(call, target, body, options)
	return call


## Reads the socket, then fires the timers that are due. In that order, so that after a long frame, or
## a phone coming back from the background, replies already received win over their own timeouts.
func poll() -> void:
	_poll_lingering()
	_poll_socket()
	_timers.tick()


# ------------------------------------------------------------------- requests

func _run_request(call: _Call, target: String, body: Variant, options: _RequestOptions) -> void:
	var result := await _attempt_request(target, body, options)
	# A token that expired mid-session is repaired on the socket that is already open, and the request
	# reissued once (CONTRACT §7.4).
	if _should_reauth(result, target):
		var renewed := await _reauth(options.cancel_token if options != null else null)
		if renewed.ok:
			result = await _attempt_request(target, body, options)
		elif renewed.cancelled:
			result = renewed
	call.settle(result)


func _attempt_request(target: String, body: Variant, options: _RequestOptions) -> _Result:
	var reply := await _send(target, body, options).wait()
	var result := _unwrap(target, reply.data) if reply.ok else reply
	# Whoever sent it. The next handshake needs the new token as much as this connection does.
	if result.ok and target == "conn.reauth" and body is Dictionary:
		_token = _text(body.get("token"), _token)
	return result


## Puts one frame on the wire. The call settles with the raw reply frame.
func _send(target: String, body: Variant, options: _RequestOptions) -> _Call:
	var call := _Call.new()
	var cancel_token: _CancelToken = options.cancel_token if options != null else null
	if cancel_token != null and cancel_token.is_cancelled:
		call.settle(_Result.cancellation())
		return call

	if _transport == null or _state != State.OPEN:
		call.settle(_failure(_Code.ServiceUnavailable, "not connected", target))
		return call

	_sequence += 1
	var id := "c%d-%x" % [_sequence, int(Time.get_unix_time_from_system() * 1000.0)]
	var timeout_ms := _options.request_timeout_ms
	if options != null and options.timeout_ms > 0:
		timeout_ms = options.timeout_ms

	var entry := Pending.new()
	entry.call = call
	entry.target = target
	entry.timer = _timers.set_timeout(_on_request_timeout.bind(id), timeout_ms)
	if cancel_token != null:
		entry.cancel_token = cancel_token
		entry.cancel_handle = cancel_token.on_cancel(_on_request_cancelled.bind(id))
	_pending[id] = entry

	var payload := {"id": id, "target": target, "body": {} if body == null else body}
	var error := _transport.send_text(_Json.encode(payload))
	if error != OK:
		_take(id)
		call.settle(_failure(_Code.ServiceUnavailable,
				"the socket refused the frame: %s" % error_string(error), target))
	return call


## Removes one pending entry and everything hanging off it. Null when it is already gone.
func _take(id: String) -> Pending:
	if not _pending.has(id):
		return null
	var entry: Pending = _pending[id]
	_pending.erase(id)
	_timers.clear_timeout(entry.timer)
	if entry.cancel_token != null:
		entry.cancel_token.off_cancel(entry.cancel_handle)
	return entry


func _take_pending() -> Array[Pending]:
	var entries: Array[Pending] = []
	for id: String in _pending.keys():
		entries.append(_take(id))
	return entries


## 1004 and not 1005: 1005 would claim the call was never delivered, and a request that was in flight
## may well have run (CONTRACT §7.2).
func _fail(entries: Array[Pending], message: String) -> void:
	for entry in entries:
		if entry.cancel_token != null and entry.cancel_token.is_cancelled:
			# Closed by what an earlier request on the same token resumed.
			entry.call.settle(_Result.cancellation())
		else:
			entry.call.settle(_failure(_Code.Timeout, message, entry.target))


func _on_request_timeout(id: String) -> void:
	var entry := _take(id)
	entry.call.settle(_failure(_Code.Timeout, "request timed out: %s" % entry.target, entry.target))


func _on_request_cancelled(id: String) -> void:
	_take(id).call.settle(_Result.cancellation())


## Maps both layers of the envelope, never collapsing them: `status` says whether the call was
## delivered, `body.code` what the business rule decided (CONTRACT §7.2).
static func _unwrap(target: String, frame: Dictionary) -> _Result:
	var body: Dictionary = frame.body if frame.get("body") is Dictionary else {}
	var trace_id := _text(body.get("traceId"))

	var status := _Json.as_long(frame.get("status"), -1)
	if status == 2:
		return _failure(_Code.UnsupportedOperation, _text(frame.get("msg"),
				"endpoint not found on this deployment: %s" % target), target, trace_id)
	if status != 0:
		return _failure(_Code.InternalError,
				_text(frame.get("msg"), "the endpoint threw"), target, trace_id)

	var code := _Json.as_long(body.get("code"), _Code.InternalError)
	if code != _Code.Ok:
		return _failure(code, _text(body.get("message"), "request failed"), target, trace_id)
	return _Result.success(body.get("data"))


static func _failure(code: int, message: String, target: String, trace_id := "") -> _Result:
	return _Result.failure(_Error.new(code, message, trace_id, target))


static func _text(value: Variant, fallback := "") -> String:
	return value if value is String else fallback


# --------------------------------------------------------------------- reauth

func _should_reauth(result: _Result, target: String) -> bool:
	return (result.error != null
			and result.error.code == _Code.TokenExpired
			and target != "conn.reauth"
			and _options.on_token_expired.is_valid())


## Swaps the token on the live socket. Cancelling ends this caller's wait, not the swap.
func _reauth(cancel_token: _CancelToken) -> _Result:
	var shared := _reauth_call
	if shared == null:
		shared = _Call.new()
		_reauth_call = shared
		_run_reauth(shared)
	if cancel_token == null or shared.is_done():
		return await shared.wait()

	var waiter := _Call.new()
	shared.completed.connect(waiter.settle)
	var handle := cancel_token.on_cancel(waiter.settle.bind(_Result.cancellation()))
	var result := await waiter.wait()
	cancel_token.off_cancel(handle)
	return result


func _run_reauth(call: _Call) -> void:
	var next := await _fetch_token()
	var result := _failure(_Code.TokenExpired, "no fresh token", "conn.reauth")
	if not next.is_empty():
		result = await _attempt_request("conn.reauth", {"token": next}, null)
	_reauth_call = null
	call.settle(result)


## Asks the application for a token. Empty when it has none, takes too long, or close() comes first.
func _fetch_token() -> String:
	if not _options.on_token_expired.is_valid():
		return ""
	var fetch := _token_fetch
	if fetch == null:
		fetch = _Call.new()
		_token_fetch = fetch
		var timer := _timers.set_timeout(_abandon_token_fetch, _options.request_timeout_ms)
		_ask_for_token(fetch)
		await fetch.wait()
		_timers.clear_timeout(timer)
	return (await fetch.wait()).data


func _ask_for_token(fetch: _Call) -> void:
	_finish_token_fetch(fetch, _text(await _options.on_token_expired.call()))


func _abandon_token_fetch() -> void:
	if _token_fetch != null:
		_finish_token_fetch(_token_fetch, "")


## An answer to a fetch that has been given up on is ignored: a call settles once.
func _finish_token_fetch(fetch: _Call, token: String) -> void:
	if _token_fetch == fetch:
		_token_fetch = null
	fetch.settle(_Result.success(token))


# --------------------------------------------------------------------- socket

func _open_socket() -> void:
	_reconnect_timer = 0
	_generation += 1
	var generation := _generation
	_set_state(State.CONNECTING if _attempt == 0 else State.RECONNECTING)
	if generation != _generation:
		return

	var transport := _create_transport()
	var error := ERR_UNCONFIGURED if transport == null else transport.connect_to(_build_url())
	if error == OK:
		_transport = transport
		if _options.connect_timeout_ms > 0:
			_connect_timer = _timers.set_timeout(_on_connect_timeout, _options.connect_timeout_ms)
	elif _attempt == 0:
		# Refused before anything reached the network: the endpoint or the factory is wrong, and
		# retrying would refuse it the same way.
		_start_failure = "could not connect to %s: %s" % [_options.endpoint, error_string(error)]
		_set_state(State.CLOSED)
	else:
		_schedule_reconnect()


func _create_transport() -> _Transport:
	if _options.transport_factory.is_valid():
		return _options.transport_factory.call()
	return _WebSocketTransport.new(_options.inbound_buffer_bytes, _options.outbound_buffer_bytes)


func _build_url() -> String:
	var params := {
		"appId": _options.app_id,
		"token": _token,
		"deviceId": _options.device_id,
		"platform": str(_options.platform),
		"v": "1",
		"cv": _options.client_version if _options.client_version else _Sdk.CLIENT_VERSION,
	}
	if _options.language:
		params["lang"] = _options.language

	var query := PackedStringArray()
	for key: String in params:
		query.append("%s=%s" % [key, str(params[key]).uri_encode()])
	return "%s%s?%s" % [_options.endpoint.rstrip("/"), _options.channel, "&".join(query)]


func _poll_socket() -> void:
	var transport := _transport
	if transport == null:
		return
	transport.poll()

	if _state != State.OPEN and transport.get_ready_state() == _Transport.State.OPEN:
		_on_socket_open()

	# Read even when the socket has just closed: the last frames arrive with the close.
	for text in transport.receive():
		if transport != _transport:
			return
		_dispatch(text)

	if transport == _transport and transport.get_ready_state() == _Transport.State.CLOSED:
		_on_socket_closed(transport.get_close_reason())


func _on_socket_open() -> void:
	_timers.clear_timeout(_connect_timer)
	_attempt = 0
	var generation := _generation
	_set_state(State.OPEN)
	if generation == _generation:
		_arm_heartbeat()


func _on_socket_closed(reason: String) -> void:
	_transport = null
	_generation += 1
	_clear_timers()
	var orphans := _take_pending()

	# The reason is the only thing that tells "you were kicked" from "the network died", and the two
	# need opposite responses.
	var kick := reason.trim_prefix(_KICK_PREFIX) if reason.begins_with(_KICK_PREFIX) else ""
	_last_kick = kick
	if _TERMINAL_KICKS.has(kick):
		_set_state(State.CLOSED)
		_emit_kick(kick)
	elif kick == _TOKEN_EXPIRED_KICK:
		_refresh_token_and_reconnect()
	else:
		_schedule_reconnect()

	_fail(orphans, "connection lost with the request in flight")


func _on_connect_timeout() -> void:
	_abandon_socket("connect-timeout")


## Gives up on a socket that has stopped answering. It is treated as closed now: on a half-open
## connection the peer never answers the close, and WebSocketPeer would wait for that indefinitely.
func _abandon_socket(reason: String) -> void:
	_drop_socket(4000, reason)
	_on_socket_closed("")


func _drop_socket(code: int, reason: String) -> void:
	_generation += 1
	if _transport == null:
		return
	var transport := _transport
	_transport = null
	transport.close(code, reason)
	_lingering.append([transport, _timers.now_ms() + _CLOSE_LINGER_MS])


func _poll_lingering() -> void:
	if _lingering.is_empty():
		return
	var now := _timers.now_ms()
	_lingering = _lingering.filter(func(entry: Array) -> bool:
		entry[0].poll()
		return entry[1] > now and entry[0].get_ready_state() != _Transport.State.CLOSED)


func _dispatch(text: String) -> void:
	var frame: Variant = _Json.decode(text)
	if not frame is Dictionary:
		return

	var entry := _take(_text(frame.get("id")))
	if entry != null:
		entry.call.settle(_Result.success(frame))
		return
	_notify(_text(frame.get("target")), frame)


func _notify(target: String, frame: Dictionary) -> void:
	if not _listeners.has(target):
		return
	for handle: int in _listeners[target].keys():
		# An earlier listener may have ended this subscription.
		if not _listeners[target].has(handle):
			continue
		var listener: Callable = _listeners[target][handle]
		if listener.is_valid():
			listener.call(frame)
		else:
			# Its object was freed without unsubscribing.
			_off(target, handle)


func _off(target: String, handle: int) -> void:
	_listeners[target].erase(handle)


func _emit_kick(reason: String) -> void:
	_notify(_PushTarget.Kick, {
		"id": "",
		"target": _PushTarget.Kick,
		"status": 0,
		"body": {"code": 0, "data": {"reason": reason}},
	})


# ------------------------------------------------------------------ reconnect

func _schedule_reconnect() -> void:
	var generation := _generation
	_set_state(State.RECONNECTING)
	if generation != _generation:
		return
	_attempt += 1
	_reconnect_timer = _timers.set_timeout(
			_open_socket, _Backoff.full_jitter_delay(_attempt, _random))


func _refresh_token_and_reconnect() -> void:
	var generation := _generation
	_set_state(State.RECONNECTING)
	if generation != _generation:
		return

	var next := await _fetch_token()
	# close(), or a close() and a new open(), while the application was fetching it.
	if generation != _generation:
		return
	if next.is_empty():
		_set_state(State.CLOSED)
		_emit_kick(_TOKEN_EXPIRED_KICK)
		return

	_token = next
	_schedule_reconnect()


# ------------------------------------------------------------------ heartbeat

func _arm_heartbeat() -> void:
	_timers.clear_timeout(_heartbeat_timer)
	_heartbeat_timer = _timers.set_timeout(_on_heartbeat, _heartbeat_seconds * 1000.0)


func _on_heartbeat() -> void:
	_arm_heartbeat()
	var generation := _generation
	var result := await request("conn.heartbeat").wait()
	if generation != _generation:
		return
	if not result.ok:
		# A missed beat on a socket the OS still believes in is the half-open case.
		_abandon_socket("heartbeat-failed")
		return

	# The server owns the cadence.
	var seconds := _Json.as_long(result.data.get("intervalSeconds")) if result.data is Dictionary else 0
	if seconds > 0 and seconds != _heartbeat_seconds:
		_heartbeat_seconds = seconds
		_arm_heartbeat()


func _clear_timers() -> void:
	for id in [_heartbeat_timer, _reconnect_timer, _connect_timer]:
		_timers.clear_timeout(id)


# ---------------------------------------------------------------------- state

func _set_state(state: State) -> void:
	if _state == state:
		return
	_state = state
	state_changed.emit(state)

	# A listener may have moved the state on, and settled these itself.
	if _state != state or (state != State.OPEN and state != State.CLOSED):
		return
	var calls := _open_calls
	_open_calls = []
	for call in calls:
		call.settle(_Result.success() if state == State.OPEN else _closed_before_open())


func _closed_before_open() -> _Result:
	if _start_failure:
		return _failure(_Code.InvalidArgument, _start_failure, "")
	var code := _Code.TokenExpired if _last_kick == _TOKEN_EXPIRED_KICK else _Code.Unauthorized
	var message := "connection closed before it opened"
	if _last_kick:
		message += ": %s%s" % [_KICK_PREFIX, _last_kick]
	return _failure(code, message, "")

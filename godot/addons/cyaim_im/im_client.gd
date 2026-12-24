class_name ImClient
extends Node
## The client applications use. Add it to the scene tree, usually as an autoload, and it drives itself:
##
## [codeblock]
## var options := ImClientOptions.new()
## options.endpoint = "wss://im.example.com"
## options.app_id = "my-app"
## options.user_id = "alice"
## options.token = token_from_my_backend
## options.device_id = my_stable_device_id
## options.cursor_store = ImFileCursorStore.for_account(
##         options.endpoint, options.app_id, options.user_id)
##
## var im := ImClient.new(options)
## add_child(im)
## im.message_received.connect(func(message):
##     my_database.insert_or_ignore(message)
##     im.commit(message.conversationId, message.seq))
##
## var connected := await im.connect_to_server()
## if connected.ok:
##     var sent := await im.invoke("msg.send", {"receiverId": "bob", "content": {"text": "hi"}})
## [/codeblock]
##
## Messages arrive at least once: ignore a messageId you already have. commit() is what stops them from
## coming again after a restart.
##
## Outside the tree nothing moves unless you call poll() yourself.

const _Call := preload("im_call.gd")
const _Code := preload("im_error_code.gd")
const _Connection := preload("im_connection.gd")
const _CursorStore := preload("im_cursor_store.gd")
const _Delivery := preload("im_delivery.gd")
const _Error := preload("im_error.gd")
const _Options := preload("im_client_options.gd")
const _PushTarget := preload("im_push_target.gd")
const _RequestOptions := preload("im_request_options.gd")
const _Result := preload("im_result.gd")

## An ImConnection.State value.
signal state_changed(state: int)
## In `seq` order within a conversation, except that a stretch the server failed to return comes later.
signal message_received(message: Dictionary)
## Part of this conversation will not be delivered, because too much was missed or the server refused it:
## reload it from `msg.history`.
signal conversation_needs_reload(conversation_id: String)
## The server ended the session. The SDK does not reconnect after this.
signal kicked(reason: String)
## A failure that belongs to no call. Printed as a warning when nothing is connected here.
signal error_raised(error: _Error)

var _connection: _Connection = null
var _delivery: _Delivery = null


func _init(options: _Options = null) -> void:
	# A paused game must keep answering heartbeats.
	process_mode = Node.PROCESS_MODE_ALWAYS
	if options != null:
		configure(options)


## For a client created without options, as an autoload is. Replaces, and closes, any earlier session.
func configure(options: _Options) -> void:
	_release()
	_connection = _Connection.new(options)
	_connection.state_changed.connect(_on_state_changed)
	_connection.on(_PushTarget.Message, _on_message_frame)
	_connection.on(_PushTarget.Kick, _on_kick_frame)

	_delivery = _Delivery.new(_connection, options)
	_delivery.message_ready.connect(message_received.emit)
	_delivery.needs_reload.connect(conversation_needs_reload.emit)
	_delivery.failed.connect(_raise)


func get_state() -> _Connection.State:
	return _Connection.State.IDLE if _connection == null else _connection.get_state()


## Coroutine. Returns once the connection is open, waiting out failed attempts; see ImConnection.open()
## for how it fails. Named so because Object.connect() connects signals.
func connect_to_server() -> _Result:
	if _connection == null:
		return _not_configured("")
	var connection := _connection
	var delivery := _delivery
	var prepared := await delivery.prepare().wait()
	if prepared.cancelled:
		return _Result.failure(_Error.new(
				_Code.Unauthorized, "disconnected before the connection opened"))
	if not prepared.ok:
		return prepared
	delivery.reopen()
	return await connection.open().wait()


## Closes the socket and saves the cursors. Idempotent. When your cursor store is a coroutine, await
## flush_cursors() first if the write must be finished, as before another client uses the store.
func disconnect_from_server() -> void:
	if _connection == null:
		return
	_delivery.dispose()
	_connection.close()


## Coroutine. Calls any endpoint by name and returns its payload. Typed methods, where they exist, are
## thin wrappers over the same path. Moves no cursor.
func invoke(target: String, body: Variant = {}, options: _RequestOptions = null) -> _Result:
	return await start(target, body, options).wait()


## As invoke(), but returns at once with the call in progress, for running several side by side.
func start(target: String, body: Variant = {}, options: _RequestOptions = null) -> _Call:
	if _connection == null:
		var call := _Call.new()
		call.settle(_not_configured(target))
		return call
	return _connection.request(target, body, options)


## You have stored every message of this conversation up to `seq`. Call it after your own write, not merely
## because the message arrived: after a restart the server sends again whatever was not committed.
##
## A commit above a stretch that is still missing takes effect once that stretch has arrived. A lower
## `seq` than before is ignored, so committing your database's positions at startup is always safe.
func commit(conversation_id: String, seq: int) -> void:
	if _delivery == null:
		push_error("[im] commit() before configure()")
		return
	_delivery.get_cursors().commit(conversation_id, seq)


## Coroutine. Writes pending commits now. It also happens by itself within
## ImClientOptions.cursor_flush_interval_ms, before every connect, and when the application goes to the
## background.
func flush_cursors() -> void:
	if _delivery != null:
		await _delivery.get_cursors().flush()


## The highest seq handed to this application since it started.
func get_delivered_seq(conversation_id: String) -> int:
	return 0 if _delivery == null else _delivery.get_cursors().delivered_seq(conversation_id)


## The position a restart resumes from.
func get_committed_seq(conversation_id: String) -> int:
	return 0 if _delivery == null else _delivery.get_cursors().committed_seq(conversation_id)


## What the cursor store holds after the next write. A copy.
func get_cursor_snapshot() -> Dictionary:
	return _CursorStore.empty_snapshot() if _delivery == null else _delivery.get_cursors().snapshot()


## How many conversations the cursor store knew at startup. 0 is a new install, unless one of the two
## methods below returns true.
func get_restored_conversation_count() -> int:
	return 0 if _delivery == null else _delivery.get_cursors().get_restored_count()


## The cursor store could not be read. Until the application restarts, live messages arrive but nothing
## missed is fetched and commits are ignored.
func has_cursor_store_failed() -> bool:
	return _delivery != null and _delivery.get_cursors().has_load_failed()


## The cursor store held the positions of another account. They were not used.
func is_cursor_scope_rejected() -> bool:
	return _delivery != null and _delivery.get_cursors().is_foreign_scope_rejected()


## Subscribes to a server event, e.g. ImPushTarget.Read: `listener(payload)`, where payload is null when
## the event has none. Returns a Callable that ends this subscription and no other; a listener subscribed
## twice is called twice. Call it after configure(), which starts over with no listeners.
func on_event(target: String, listener: Callable) -> Callable:
	if _connection == null:
		push_error("[im] on_event() before configure()")
		return func() -> void: pass
	return _connection.on(target, _deliver_event.bind(listener))


## One step of the SDK. The scene tree calls it every frame; call it yourself only outside the tree.
func poll(_delta := 0.0) -> void:
	if _connection != null:
		_connection.poll()


func _process(delta: float) -> void:
	poll(delta)


func _notification(what: int) -> void:
	match what:
		NOTIFICATION_APPLICATION_PAUSED, NOTIFICATION_APPLICATION_FOCUS_OUT, NOTIFICATION_WM_CLOSE_REQUEST:
			# The likeliest moments to be killed without warning.
			if _delivery != null:
				_delivery.suspend()
		NOTIFICATION_PREDELETE:
			_release()


## Ends the session without telling this node's own listeners. Calls still in flight fail with 1004.
func _release() -> void:
	if _connection == null:
		return
	_connection.state_changed.disconnect(_on_state_changed)
	disconnect_from_server()


func _on_state_changed(state: int) -> void:
	if state == _Connection.State.OPEN:
		_delivery.on_open()
	else:
		_delivery.on_connection_lost()
	state_changed.emit(state)


func _on_message_frame(frame: Dictionary) -> void:
	var message: Variant = _payload(frame)
	if message is Dictionary:
		_delivery.handle_message(message)


func _on_kick_frame(frame: Dictionary) -> void:
	# The server also announces a kick as an ordinary frame just before it closes the socket. That one
	# does not end the session yet, and for an expired token never will.
	if get_state() != _Connection.State.CLOSED:
		return
	kicked.emit(_payload(frame).reason)


func _deliver_event(frame: Dictionary, listener: Callable) -> void:
	if listener.is_valid():
		listener.call(_payload(frame))


func _raise(error: _Error) -> void:
	if error_raised.get_connections().is_empty():
		push_warning("[im] %s" % error)
	else:
		error_raised.emit(error)


static func _payload(frame: Dictionary) -> Variant:
	return frame.body.get("data") if frame.get("body") is Dictionary else null


static func _not_configured(target: String) -> _Result:
	return _Result.failure(_Error.new(
			_Code.InvalidArgument, "ImClient has no options: call configure() first", "", target))

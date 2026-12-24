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
##     var sent := await im.msg.send({"receiverId": "bob", "content": {"text": "hi"}})
## [/codeblock]
##
## Messages arrive at least once: ignore a messageId you already have. commit() is what stops them from
## coming again after a restart.
##
## Outside the tree nothing moves unless you call poll() yourself.

const _Call := preload("im_call.gd")
const _Code := preload("im_error_code.gd")
const _ConnApi := preload("im_conn_api.gd")
const _Connection := preload("im_connection.gd")
const _ConvApi := preload("im_conv_api.gd")
const _CursorStore := preload("im_cursor_store.gd")
const _Delivery := preload("im_delivery.gd")
const _DeskApi := preload("im_desk_api.gd")
const _DeskEvents := preload("im_desk_events.gd")
const _DeviceLogs := preload("im_device_logs.gd")
const _DiagApi := preload("im_diag_api.gd")
const _Error := preload("im_error.gd")
const _FriendApi := preload("im_friend_api.gd")
const _GroupApi := preload("im_group_api.gd")
const _Http := preload("im_http.gd")
const _KeysApi := preload("im_keys_api.gd")
const _Log := preload("im_log.gd")
const _MediaApi := preload("im_media_api.gd")
const _ModerationApi := preload("im_moderation_api.gd")
const _MsgApi := preload("im_msg_api.gd")
const _Options := preload("im_client_options.gd")
const _PushApi := preload("im_push_api.gd")
const _PushTarget := preload("im_push_target.gd")
const _RequestOptions := preload("im_request_options.gd")
const _Result := preload("im_result.gd")
const _RoomApi := preload("im_room_api.gd")
const _RoomEvents := preload("im_room_events.gd")
const _StreamEvents := preload("im_stream_events.gd")
const _UserApi := preload("im_user_api.gd")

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

## Every endpoint of the server, as `im.<namespace>.<method>`: `msg.streamBegin` is
## `im.msg.stream_begin()`. All of them are coroutines that take a Dictionary, listed in ImModels, and
## return an ImResult.
var conn := _ConnApi.new(start)
var msg := _MsgApi.new(start, _remember_own_send)
var conv := _ConvApi.new(start)
var user := _UserApi.new(start)
var friend := _FriendApi.new(start)
var group := _GroupApi.new(start)
var media := _MediaApi.new(start)
var push := _PushApi.new(start, _is_open, _note)
var moderation := _ModerationApi.new(start)
var desk := _DeskApi.new(start)
var room := _RoomApi.new(start)
var keys := _KeysApi.new(start)
var diag := _DiagApi.new(start)
## What the operator of the application can ask this device for. configure() starts a new one.
var log := _Log.new()

var _connection: _Connection = null
var _delivery: _Delivery = null
var _device_logs: _DeviceLogs = null
var _user_id := ""
var _device_id := ""
var _push_warned := false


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

	_user_id = options.user_id
	_device_id = options.device_id
	_push_warned = false
	push.clear_token()
	log = _Log.new(options.log_store, _connection.get_timers())
	_device_logs = _DeviceLogs.new(diag, log, _device_id,
			options.http if options.http.is_valid() else _send_http)
	on_event(_PushTarget.System, _device_logs.on_system_event)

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
	# Nothing may poll this client from here on.
	log.flush()


## Coroutine. Ends the session for good: unregisters the push token while there still is a connection,
## saves the cursors, disconnects. After a plain disconnect_from_server() this device goes on receiving
## offline push for the user.
func logout() -> void:
	if _connection == null:
		return
	var connection := _connection
	if not push.get_current_token().is_empty() and _is_open():
		var result := await push.unregister()
		if result.error != null:
			_raise(result.error)
	if connection != _connection:
		return
	push.clear_token()
	await flush_cursors()
	if connection == _connection:
		disconnect_from_server()


## Coroutine. Calls any endpoint by name and returns its payload. For endpoints newer than
## this SDK; the typed methods, like im.msg.send(), check and fill in more. Moves no cursor.
func invoke(target: String, body: Variant = {}, options: _RequestOptions = null) -> _Result:
	return await start(target, body, options).wait()


## As invoke(), but returns at once with the call in progress, for running several side by side.
func start(target: String, body: Variant = {}, options: _RequestOptions = null) -> _Call:
	if _connection == null:
		var call := _Call.new()
		call.settle(_not_configured(target))
		return call
	return _connection.request(target, body, options)


# The names below are shorthand for the namespaces above, kept for as long as every other SDK keeps them.

## Coroutine. `im.msg.send()`.
func send(request: Dictionary, options: _RequestOptions = null) -> _Result:
	return await msg.send(request, options)


## Coroutine. `target` has one of `receiverId`, `groupId` and `conversationId`.
func send_text(target: Dictionary, text: String) -> _Result:
	return await msg.send(target.merged({"content": {"text": text}}, true))


## Coroutine. Without `before_seq`, the newest messages.
func history(conversation_id: String, before_seq := 0, limit := 20) -> _Result:
	var request := {"conversationId": conversation_id, "limit": limit}
	if before_seq > 0:
		request.beforeSeq = before_seq
	return await msg.history(request)


## Coroutine.
func recall(conversation_id: String, message_id: String, reason := "") -> _Result:
	var request := {"conversationId": conversation_id, "messageId": message_id}
	if not reason.is_empty():
		request.reason = reason
	return await msg.recall(request)


## Coroutine.
func react(conversation_id: String, message_id: String, emoji: String, add := true) -> _Result:
	return await msg.react({
		"conversationId": conversation_id, "messageId": message_id, "emoji": emoji, "add": add})


## Coroutine.
func set_typing(conversation_id: String, typing := true) -> _Result:
	return await msg.typing({"conversationId": conversation_id, "typing": typing})


## Coroutine. `im.conv.list()`.
func conversations(updated_after := 0, cursor := "", limit := 50) -> _Result:
	var request := {"updatedAfter": updated_after, "limit": limit}
	if not cursor.is_empty():
		request.cursor = cursor
	return await conv.list(request)


## Coroutine. `im.conv.read()`.
func mark_read(conversation_id: String, read_seq: int) -> _Result:
	return await conv.read({"conversationId": conversation_id, "readSeq": read_seq})


## Coroutine. `im.conv.unread_total()`.
func total_unread() -> _Result:
	return await conv.unread_total()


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


## The cursor store could not be read. Live messages arrive, but nothing missed is fetched and commits are
## ignored, until a client loads the store successfully. If the store is damaged a restart does not help;
## the README says how to recover.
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


# One subscription for each server event. All return the Callable that ends it, as on_event() does. New
# messages and the end of the session are the signals message_received and kicked.

## A message was changed after it was sent: `{conversationId, messageId, seq, kind, operatorId, updateTime}`,
## where `kind` is `recall` (adds `recalled`), `edit` (`edited`, `content`), `delete` (`messageIds`) or
## `reaction` (`emoji`, `reactionAdded`).
func on_message_update(listener: Callable) -> Callable:
	return _on_fields(_PushTarget.MessageUpdate, listener)


## This user's own view of a conversation changed, perhaps on another device: `{conversationId, kind,
## readSeq, unreadCount, minSeq, pinned, muted, draft, tags, manuallyUnread, deleted, updatedAt}`.
func on_conversation_update(listener: Callable) -> Callable:
	return _on_fields(_PushTarget.ConversationUpdate, listener)


## Somebody read: `{conversationId, userId, readTime}`, with `readSeq` for a whole conversation or
## `messageIds` for single messages.
func on_read(listener: Callable) -> Callable:
	return _on_fields(_PushTarget.Read, listener)


## `{conversationId, userId, typing, serverTime}`.
func on_typing(listener: Callable) -> Callable:
	return _on_fields(_PushTarget.Typing, listener)


## A user watched with im.user.subscribe_presence() went on or off line: ImModels.PresenceState.
func on_presence(listener: Callable) -> Callable:
	return _on_fields(_PushTarget.Presence, listener)


## A contact, request or block changed. `action` says how: `request`, `accepted`, `rejected`, `deleted`,
## `updated`, `blocked`, `unblocked`.
func on_friend(listener: Callable) -> Callable:
	return _on_fields(_PushTarget.Friend, listener)


## A group changed.
func on_group(listener: Callable) -> Callable:
	return _on_fields(_PushTarget.Group, listener)


## Anything on `evt.system`, as `{event, body}`. on_room_event() picks out the room events.
func on_system(listener: Callable) -> Callable:
	return _on_fields(_PushTarget.System, listener)


## A room event: see ImRoomEvents.
func on_room_event(listener: Callable) -> Callable:
	return on_event(_PushTarget.System, _deliver_read.bind(_RoomEvents.read, listener))


## A frame of a streamed reply: see ImStreamEvents, and ImStreamAssembler to put them together.
func on_stream_event(listener: Callable) -> Callable:
	return on_event(_PushTarget.Stream, _deliver_read.bind(_StreamEvents.read, listener))


## A customer service event: see ImDeskEvents.
func on_desk_event(listener: Callable) -> Callable:
	return on_event(_PushTarget.Desk, _deliver_read.bind(_DeskEvents.read, listener))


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
				log.flush()
		NOTIFICATION_PREDELETE:
			_release()


## Ends the session without telling this node's own listeners. Calls still in flight fail with 1004.
func _release() -> void:
	if _connection == null:
		return
	_connection.state_changed.disconnect(_on_state_changed)
	disconnect_from_server()


func _on_state_changed(state: int) -> void:
	log.info("connection %s" % str(_Connection.State.find_key(state)).to_lower())
	if state == _Connection.State.OPEN:
		log.info("connected as %s on %s" % [_user_id, _device_id])
		_register_push()
		_delivery.on_open()
		_device_logs.check()
	else:
		_delivery.on_connection_lost()
	state_changed.emit(state)


func _send_http(url: String, headers: PackedStringArray, method: HTTPClient.Method,
		body: PackedByteArray) -> int:
	return await _Http.send(self, url, headers, method, body)


func _is_open() -> bool:
	return get_state() == _Connection.State.OPEN


func _note(text: String) -> void:
	log.debug(text)


func _remember_own_send(reply: Dictionary) -> void:
	if _delivery != null:
		_delivery.remember_own_send(reply)


func _register_push() -> void:
	if await push.register_on_connect() or _push_warned:
		return
	_push_warned = true
	log.warn("push token held but never registered; offline push will not reach this device")
	push_warning("[im] the push token could not be registered. Offline push will not reach this device; "
			+ "the SDK tries again on the next connect.")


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


func _on_fields(target: String, listener: Callable) -> Callable:
	return on_event(target, _deliver_read.bind(_fields_or_null, listener))


static func _fields_or_null(payload: Variant) -> Variant:
	return payload if payload is Dictionary else null


static func _deliver_read(payload: Variant, reader: Callable, listener: Callable) -> void:
	var event: Variant = reader.call(payload)
	if event != null and listener.is_valid():
		listener.call(event)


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

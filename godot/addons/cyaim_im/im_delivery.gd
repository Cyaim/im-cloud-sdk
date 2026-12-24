class_name ImDelivery
extends RefCounted
## Internal. Everything between a message frame and the application: the place where cursors and gap
## repair belong (CONTRACT §5). ImClient calls the hooks below and forwards the signals.
##
## This version hands live messages straight over. It keeps no position, so it neither notices a
## skipped `seq` nor fetches what arrived while the application was away.

const _Connection := preload("im_connection.gd")
const _Error := preload("im_error.gd")
const _Json := preload("im_json.gd")
const _Options := preload("im_client_options.gd")

signal message_ready(message: Dictionary)
signal needs_reload(conversation_id: String)
signal failed(error: _Error)

var _connection: _Connection
var _options: _Options


func _init(connection: _Connection, options: _Options) -> void:
	_connection = connection
	_options = options


## Before every connect; may be a coroutine. Loading the cursor store goes here, once.
func prepare() -> void:
	pass


## Before every connect, after prepare(). Undoes dispose().
func reopen() -> void:
	pass


## The connection has just opened. The `conn.sync` run starts here.
func on_open() -> void:
	pass


## The connection has left the open state. Retries scheduled for that socket are dropped here.
func on_connection_lost() -> void:
	pass


func handle_message(raw: Dictionary) -> void:
	message_ready.emit(normalize(raw))


## The reply to this device's own `msg.send`, which carries a `seq` the cursor must learn.
func remember_own_send(_reply: Dictionary) -> void:
	pass


## Write what is pending now: the application is going to the background, or disconnecting.
func flush() -> void:
	pass


## The application disconnected.
func dispose() -> void:
	pass


## Gives the fields the SDK computes with their real types; the server may write a number as a string.
static func normalize(raw: Dictionary) -> Dictionary:
	var message := raw.duplicate()
	message["messageId"] = _Json.as_id(raw.get("messageId"))
	for field: String in ["seq", "sendTime", "createTime"]:
		message[field] = _Json.as_long(raw.get(field))
	return message

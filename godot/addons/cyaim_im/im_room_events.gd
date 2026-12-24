class_name ImRoomEvents
extends RefCounted
## What rooms push besides messages, and how to tell a room message apart.
##
## An event is a Dictionary: `event`, `roomId`, `operatorId`, and `userId` and `untilMs` when it has them.
## Everybody in the room gets it, the user it is about included.

const _Enums := preload("im_enums.gd")
const _Json := preload("im_json.gd")

## Without `userId` it is about the whole room. The same event announces an unmute; see is_mute_active().
const Muted := "room.muted"
## `userId` was removed, and cannot send until they join again.
const Kicked := "room.kicked"
## The room is gone.
const Destroyed := "room.destroyed"

## Room `lobby` is the conversation `r_lobby`.
const CONVERSATION_PREFIX := "r_"


## Reads an `evt.system` payload. Null for anything that is not a room event: other things share that
## target. Names and fields this build does not know are kept.
static func read(data: Variant) -> Variant:
	if not data is Dictionary:
		return null
	var name: Variant = data.get("event")
	var body: Variant = data.get("body")
	if not (name is String and name.begins_with("room.") and body is Dictionary):
		return null
	if not (body.get("roomId") is String and not body.roomId.is_empty()):
		return null

	var event: Dictionary = body.duplicate()
	event.event = name
	event.operatorId = body.operatorId if body.get("operatorId") is String else ""
	if not (body.get("userId") is String and not body.userId.is_empty()):
		event.erase("userId")
	# Being absent is what says unmute.
	var until: Variant = _Json.as_whole(body.get("untilMs"))
	if until == null:
		event.erase("untilMs")
	else:
		event.untilMs = until
	return event


## Whether a Muted event leaves its target muted. False when it was an unmute. `now_ms` is unix time and
## defaults to now.
static func is_mute_active(event: Dictionary, now_ms := -1) -> bool:
	var now := now_ms if now_ms >= 0 else int(Time.get_unix_time_from_system() * 1000.0)
	return event.get("event") == Muted and event.get("untilMs", 0) > now


## The room a message was said in, or "" when it is not a room message.
static func room_id_of(message: Dictionary) -> String:
	if message.get("conversationType") != _Enums.ConversationType.ChatRoom:
		return ""
	var id: Variant = message.get("conversationId")
	return id.substr(2) if id is String and id.begins_with(CONVERSATION_PREFIX) else ""

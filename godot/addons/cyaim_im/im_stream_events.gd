class_name ImStreamEvents
extends RefCounted
## The frames of a streamed reply, `evt.stream`. A stream is not a message until it completes: its frames
## go to the members online at the moment, and a missing one is never sent again. The finished message
## arrives through ImClient.message_received, before or after the last frame.

const _Json := preload("im_json.gd")

## The first frame, `index` 0. May have a `placeholder`.
const Begin := "begin"
## The next piece of text, in `delta`.
const Delta := "delta"
## It became a message, `messageId` with `seq`.
const Completed := "completed"
## It ended without a message. `abortReason` says why.
const Aborted := "aborted"

const _PHASE_FIELDS: Array[String] = ["delta", "placeholder", "messageId", "seq", "abortReason"]


## Reads an `evt.stream` payload, or null when it is not one. Always has `phase` (a constant above),
## `streamId`, `conversationId`, `senderId`, `index` and `done`, and the fields of its phase only.
static func read(data: Variant) -> Variant:
	if not data is Dictionary:
		return null
	for key: String in ["streamId", "conversationId"]:
		if not (data.get(key) is String and not data[key].is_empty()):
			return null
	var index: Variant = _Json.as_whole(data.get("index"))
	if index == null or index < 0:
		return null

	var event: Dictionary = data.duplicate()
	for key in _PHASE_FIELDS:
		event.erase(key)
	event.index = index
	event.done = data.get("done") is bool and data.done
	event.senderId = data.senderId if data.get("senderId") is String else ""

	var message_id := _Json.as_id(data.get("messageId"))
	if not event.done:
		event.phase = Begin if index == 0 else Delta
	else:
		event.phase = Aborted if message_id.is_empty() else Completed

	match event.phase:
		Begin:
			if data.get("placeholder") is Dictionary:
				event.placeholder = data.placeholder
		Delta:
			event.delta = data.delta if data.get("delta") is String else ""
		Completed:
			event.messageId = message_id
			var seq: Variant = _Json.as_whole(data.get("seq"))
			if seq != null:
				event.seq = seq
		Aborted:
			if data.get("abortReason") is String:
				event.abortReason = data.abortReason
	return event

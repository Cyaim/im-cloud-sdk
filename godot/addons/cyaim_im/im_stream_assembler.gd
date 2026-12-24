class_name ImStreamAssembler
extends RefCounted
## Puts the pieces of streamed replies together by number. Pass it every event of
## ImClient.on_stream_event().
##
## A stream comes back as a Dictionary, a copy each time: `streamId`, `conversationId`, `senderId`,
## `status`, `text`, `intact`, and when known `placeholder`, `messageId`, `seq`, `abortReason`.
##
## `text` stops at the first missing piece, and `intact` is then false. Nothing is fetched again: once the
## stream has completed, show the message that arrives through ImClient.message_received instead.

const _Events := preload("im_stream_events.gd")

const Streaming := "streaming"
const Completed := "completed"
const Aborted := "aborted"

## Finished streams remembered, so that a piece arriving after the end does not start a stream of its own.
var _max_finished: int
var _states := {}
## Oldest first.
var _finished: Array[String] = []


func _init(max_finished := 256) -> void:
	_max_finished = maxi(0, max_finished)


## Takes one event, and returns the stream as it now stands.
func apply(event: Dictionary) -> Dictionary:
	var id: String = event.streamId
	if not _states.has(id):
		_states[id] = {
			"known": {"streamId": id, "conversationId": event.conversationId,
					"senderId": event.senderId, "status": Streaming},
			"pieces": {}, "highest": 0, "terminal": -1,
		}
	var state: Dictionary = _states[id]
	var known: Dictionary = state.known

	match event.phase:
		_Events.Begin:
			if event.has("placeholder") and not known.has("placeholder"):
				known.placeholder = event.placeholder
		_Events.Delta:
			var past_end: bool = state.terminal >= 0 and event.index >= state.terminal
			if event.index >= 1 and not past_end and not state.pieces.has(event.index):
				state.pieces[event.index] = event.get("delta", "")
				state.highest = maxi(state.highest, event.index)
		_Events.Completed, _Events.Aborted:
			# The first ending counts.
			if known.status == Streaming:
				_finish(state, event)
	return _snapshot(state)


## An empty Dictionary when the stream is not known.
func get_stream(stream_id: String) -> Dictionary:
	return _snapshot(_states[stream_id]) if _states.has(stream_id) else {}


## The completed stream that became this message, or an empty Dictionary.
func get_by_message_id(message_id: String) -> Dictionary:
	for state: Dictionary in _states.values():
		if state.known.get("messageId") == message_id:
			return _snapshot(state)
	return {}


func get_streams() -> Array[Dictionary]:
	var streams: Array[Dictionary] = []
	for state: Dictionary in _states.values():
		streams.append(_snapshot(state))
	return streams


func forget(stream_id: String) -> void:
	_states.erase(stream_id)
	_finished.erase(stream_id)


## Call it after a reconnect: a stream that was open then will never get its last frame here.
func clear() -> void:
	_states.clear()
	_finished.clear()


func _finish(state: Dictionary, event: Dictionary) -> void:
	var known: Dictionary = state.known
	state.terminal = event.index
	for index: int in state.pieces.keys():
		if index >= event.index:
			state.pieces.erase(index)
	known.status = Completed if event.phase == _Events.Completed else Aborted
	for key: String in ["messageId", "seq", "abortReason"]:
		if event.has(key):
			known[key] = event[key]

	_finished.append(known.streamId)
	while _finished.size() > _max_finished:
		_states.erase(_finished.pop_front())


static func _snapshot(state: Dictionary) -> Dictionary:
	var text := PackedStringArray()
	var next := 1
	while state.pieces.has(next):
		text.append(state.pieces[next])
		next += 1
	var last: int = state.terminal - 1 if state.terminal >= 0 else state.highest

	var stream: Dictionary = state.known.duplicate()
	stream.text = "".join(text)
	stream.intact = next > last
	return stream

class_name ImTimers
extends RefCounted
## One-shot timers driven by polling. There are no threads and no SceneTreeTimer, so the whole SDK
## runs on one clock that a test can replace.

var _clock: Callable
var _next_id := 1
## id -> [due_ms, callback], in the order they were set.
var _entries := {}


func _init(clock := Callable()) -> void:
	_clock = clock if clock.is_valid() else Time.get_ticks_msec


func now_ms() -> int:
	return _clock.call()


func set_timeout(callback: Callable, delay_ms: float) -> int:
	var id := _next_id
	_next_id += 1
	_entries[id] = [now_ms() + ceili(delay_ms), callback]
	return id


## An id that has fired, was cleared, or is 0 is ignored.
func clear_timeout(id: int) -> void:
	_entries.erase(id)


func pending_count() -> int:
	return _entries.size()


## Fires everything due, earliest first. A timer set by a callback waits for the next tick even if it
## is due already, so a zero delay cannot spin.
func tick() -> void:
	var now := now_ms()
	var due: Array[int] = []
	for id: int in _entries:
		if _entries[id][0] <= now:
			due.append(id)
	# Ids break ties: sort_custom is not stable.
	due.sort_custom(func(a: int, b: int) -> bool:
		return [_entries[a][0], a] < [_entries[b][0], b])

	for id in due:
		# An earlier callback in this tick may have cleared it.
		if not _entries.has(id):
			continue
		var callback: Callable = _entries[id][1]
		_entries.erase(id)
		callback.call()

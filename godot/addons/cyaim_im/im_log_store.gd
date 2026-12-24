class_name ImLogStore
extends RefCounted
## Where the SDK's log lines are kept. Extend it to keep them across a restart. Every method may be a
## coroutine. A line is `{"t": unix_ms, "level": String, "msg": String}`.


## False when the lines were not stored.
func append(_lines: Array) -> bool:
	return false


## Every line, oldest first, or null when they cannot be read.
func read() -> Variant:
	return null


func clear() -> bool:
	return false

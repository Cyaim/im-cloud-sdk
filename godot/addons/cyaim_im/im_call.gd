class_name ImCall
extends RefCounted
## A call in progress. `await call.wait()` works before and after it settles; awaiting `completed`
## directly on a call that has already settled waits forever.

const _Result := preload("im_result.gd")

signal completed(result: _Result)

## Null until the call settles.
var result: _Result = null


func is_done() -> bool:
	return result != null


func wait() -> _Result:
	if result == null:
		await completed
	return result


## Internal. The first settlement wins.
func settle(value: _Result) -> void:
	if result != null:
		return
	result = value
	completed.emit(value)

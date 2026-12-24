class_name ImCancelToken
extends RefCounted
## Abandons the reply of every call it was passed to.
##
## It does not undo the server-side effect: a cancelled `msg.send` may well have sent the message.
## Reissue it with the same `clientMsgId` and the server returns the original result (CONTRACT §7.5).

var is_cancelled := false

## handle -> Callable. Not a signal: Godot ignores bound arguments when it compares Callables, so a
## signal takes the callbacks of two requests for one.
var _callbacks := {}
var _next_handle := 1


func cancel() -> void:
	if is_cancelled:
		return
	is_cancelled = true
	for handle: int in _callbacks.keys():
		# What an earlier one resumed may have ended this one's request.
		if _callbacks.has(handle):
			_callbacks[handle].call()


## Internal. Returns the handle for off_cancel().
func on_cancel(callback: Callable) -> int:
	var handle := _next_handle
	_next_handle += 1
	_callbacks[handle] = callback
	return handle


## Internal.
func off_cancel(handle: int) -> void:
	_callbacks.erase(handle)

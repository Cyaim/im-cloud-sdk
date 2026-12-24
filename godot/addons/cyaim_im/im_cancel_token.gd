class_name ImCancelToken
extends RefCounted
## Abandons the reply of every call it was passed to.
##
## It does not undo the server-side effect: a cancelled `msg.send` may well have sent the message.
## Reissue it with the same `clientMsgId` and the server returns the original result (CONTRACT §7.5).

signal cancelled

var is_cancelled := false


func cancel() -> void:
	if is_cancelled:
		return
	is_cancelled = true
	cancelled.emit()

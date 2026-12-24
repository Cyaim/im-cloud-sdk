class_name ImError
extends RefCounted
## Any non-zero business code, and every transport failure (CONTRACT §7).
##
## `trace_id` and `target` turn a bug report into one server-side query: log both.

const _Code := preload("im_error_code.gd")

const _RETRYABLE: Array[int] = [
	_Code.InternalError, _Code.RateLimited, _Code.Timeout, _Code.ServiceUnavailable,
]
const _REQUIRES_REAUTH: Array[int] = [
	_Code.Unauthorized, _Code.TokenExpired, _Code.TokenInvalid,
]
const _HELD_FOR_REPAIR: Array[int] = [
	_Code.Unauthorized, _Code.TokenExpired, _Code.TokenInvalid,
	_Code.AppDisabled, _Code.AppSuspended, _Code.AppDeleted,
]

## An ImErrorCode value.
var code: int
var message: String
## Empty when the server sent none.
var trace_id: String
## The endpoint that failed. Empty for a failure that belongs to no call.
var target: String

## True for exactly 1000, 1003, 1004 and 1005. The SDK never retries a business call itself.
var is_retryable: bool:
	get:
		return is_retryable_code(code)

## True for 1100, 1101 and 1102: a fresh token fixes these, a fresh request does not.
var requires_reauth: bool:
	get:
		return requires_reauth_code(code)


func _init(p_code: int, p_message: String, p_trace_id := "", p_target := "") -> void:
	code = p_code
	message = p_message
	trace_id = p_trace_id
	target = p_target


func _to_string() -> String:
	var text := "ImError %d: %s" % [code, message]
	if not target.is_empty():
		text += " (%s)" % target
	if not trace_id.is_empty():
		text += " trace %s" % trace_id
	return text


static func is_retryable_code(value: int) -> bool:
	return _RETRYABLE.has(value)


static func requires_reauth_code(value: int) -> bool:
	return _REQUIRES_REAUTH.has(value)


## The codes the SDK's own gap repair neither settles on nor retries on the same connection. Terminal
## for a business call; something outside the call cures each of them (CONTRACT §7.3).
static func is_held_for_repair_code(value: int) -> bool:
	return _HELD_FOR_REPAIR.has(value)

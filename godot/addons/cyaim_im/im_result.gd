class_name ImResult
extends RefCounted
## What a call came to. GDScript has no exceptions, so failures are returned: check `ok` first.
##
## Exactly one of three: `ok` with `data`; not ok with `error`; `cancelled`, with neither. A cancelled
## call has no ImError because nothing failed (CONTRACT §7.5).

const _Error := preload("im_error.gd")

var ok := false
## The unwrapped payload, null when the endpoint returns none.
var data: Variant = null
var error: _Error = null
var cancelled := false


static func success(value: Variant = null) -> RefCounted:
	var result := new()
	result.ok = true
	result.data = value
	return result


static func failure(failed: _Error) -> RefCounted:
	var result := new()
	result.error = failed
	return result


static func cancellation() -> RefCounted:
	var result := new()
	result.cancelled = true
	return result

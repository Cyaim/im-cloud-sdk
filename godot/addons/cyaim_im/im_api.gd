extends RefCounted
## Internal. What the namespaces of ImClient share.

const _Call := preload("im_call.gd")
const _Code := preload("im_error_code.gd")
const _Error := preload("im_error.gd")
const _Json := preload("im_json.gd")
const _Models := preload("im_models.gd")
const _Options := preload("im_request_options.gd")
const _Result := preload("im_result.gd")

const _TEXT := 1

## `func(target, body, options) -> ImCall`.
var _start: Callable


func _init(start: Callable) -> void:
	_start = start


func _call(target: String, body: Dictionary, options: _Options, shape := {}) -> _Result:
	if not _start.is_valid():
		return _Result.failure(_Error.new(_Code.InvalidArgument, "the ImClient was freed", "", target))
	if OS.is_debug_build():
		_warn_about_unknown_fields(target, body, shape)
	var call: _Call = _start.call(target, body, options)
	return await call.wait()


## A copy of a message with the three fields a send must have.
static func _fill_in(message: Dictionary) -> Dictionary:
	var filled := message.duplicate()
	if filled.get("contentType") == null:
		filled.contentType = _TEXT
	if filled.get("clientMsgId") == null:
		filled.clientMsgId = _new_client_msg_id()
	if filled.get("sendTime") == null:
		filled.sendTime = _unix_ms()
	return filled


static func _unix_ms() -> int:
	return int(Time.get_unix_time_from_system() * 1000.0)


## Not from the global random generator: a game that seeds it would repeat its ids, and the server
## drops a repeated id as a duplicate.
static func _new_client_msg_id() -> String:
	return "%s-%s" % [String.num_int64(_unix_ms(), 36), Crypto.new().generate_random_bytes(6).hex_encode()]


## The server may write a 64-bit number as a string (CONTRACT §2).
static func _repair(fields: Dictionary, longs: Array, ids: Array) -> void:
	for key: String in longs:
		fields[key] = _Json.as_long(fields.get(key))
	for key: String in ids:
		fields[key] = _Json.as_id(fields.get(key))


## The Dictionaries in a list field of a reply.
static func _list(result: _Result, field: String) -> Array:
	if not (result.ok and result.data is Dictionary):
		return []
	if not result.data.get(field) is Array:
		result.data[field] = []
	return result.data[field].filter(func(item: Variant) -> bool: return item is Dictionary)


## GDScript cannot check the keys of a Dictionary, and the server silently ignores one it does not know.
static func _warn_about_unknown_fields(target: String, fields: Dictionary, shape: Dictionary) -> void:
	var shapes: Dictionary = (_Models as GDScript).get_script_constant_map()
	for key: Variant in fields:
		if not shape.has(key):
			push_warning("[im] %s has no field \"%s\"; the server ignores it. Fields: %s" % [
					target, key, ", ".join(PackedStringArray(shape.keys()))])
			continue
		var type: String = shape[key].trim_suffix("?")
		var nested: Variant = shapes.get(type.trim_prefix("Array[").trim_suffix("]"))
		if not nested is Dictionary:
			continue
		var items: Array = fields[key] if fields[key] is Array else [fields[key]]
		for item: Variant in items:
			if item is Dictionary:
				_warn_about_unknown_fields("%s %s" % [target, key], item, nested)

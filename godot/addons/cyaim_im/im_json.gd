class_name ImJson
extends RefCounted
## JSON as the wire needs it.
##
## Godot parses every number to a float and writes the float 5.0 as `5.0`, which the server refuses
## for an integer field. So whole numbers become int in both directions, and the application sees a
## `seq` it can print and compare.

## The largest whole number a float holds exactly.
const _MAX_SAFE := 9007199254740992.0

static var _warned_about_numeric_id := false


static func encode(value: Variant) -> String:
	return JSON.stringify(_whole_numbers_to_int(value), "", false, true)


## The decoded value, or null when the text is not JSON. Unlike JSON.parse_string it logs nothing:
## a malformed frame is dropped, not reported as an engine error.
static func decode(text: String) -> Variant:
	var json := JSON.new()
	if json.parse(text) != OK:
		return null
	return _whole_numbers_to_int(json.data)


## A wire number that may have arrived as a JSON string (CONTRACT §2).
static func as_long(value: Variant, fallback := 0) -> int:
	match typeof(value):
		TYPE_INT:
			return value
		TYPE_FLOAT:
			return int(value) if is_finite(value) else fallback
		TYPE_STRING:
			var text: String = value
			if text.is_valid_int():
				return text.to_int()
			if text.is_valid_float():
				return int(text.to_float())
	return fallback


## As as_long(), but null for what is not a whole number.
static func as_whole(value: Variant) -> Variant:
	var number := as_long(value, -1)
	if number == -1 and not (value is int and value == -1) and str(value) != "-1":
		return null
	if value is float and value != floorf(value):
		return null
	if value is String and not value.is_valid_int() and value.to_float() != floorf(value.to_float()):
		return null
	return number


## A message id in its wire form, a string. Ids are around 2^58, beyond what a float holds, so one that
## arrives as a number has lost digits before this SDK can see it; that takes a server older than
## this SDK, and is reported once.
static func as_id(value: Variant) -> String:
	if value == null:
		return ""
	if (value is int or value is float) and not _warned_about_numeric_id:
		_warned_about_numeric_id = true
		push_warning("[im] the server sent a numeric message id. It has already lost precision, so "
				+ "calls that send it back may fail. The server is older than this SDK.")
	return str(int(value)) if value is float else str(value)


## A copy with every whole-number float turned into an int, at any depth.
static func _whole_numbers_to_int(value: Variant) -> Variant:
	match typeof(value):
		TYPE_FLOAT:
			if absf(value) <= _MAX_SAFE and value == floorf(value):
				return int(value)
		TYPE_DICTIONARY:
			var fields := {}
			for key: Variant in value:
				fields[key] = _whole_numbers_to_int(value[key])
			return fields
		TYPE_ARRAY:
			var items := []
			for item: Variant in value:
				items.append(_whole_numbers_to_int(item))
			return items
	return value

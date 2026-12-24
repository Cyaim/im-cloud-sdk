extends RefCounted
## Holds a request body against the C# types the server declares in endpoint-inventory.json, as Judge does in
## typescript/test/wire-kinds.test.ts. The body must have been decoded by ImJson, which leaves a float only
## where the frame had a fraction.

const INTEGER_TYPES := ["long", "int", "short", "byte", "sbyte", "uint", "ulong", "ushort"]
const FRACTIONAL_TYPES := ["double", "float", "decimal"]

## Declared type -> the fields that some body sent with a value. Nested types included.
var seen := {}

var _types: Dictionary
var _enums: Dictionary
## Off for frames the client builds itself, whose lists may be empty.
var _empty_proves_nothing: bool
var _problems := PackedStringArray()
var _list := RegEx.create_from_string("^(?:List|IList|IReadOnlyList|ICollection|IEnumerable)<(.+)>$|^(.+)\\[\\]$")
var _map := RegEx.create_from_string("^(?:Dictionary|IDictionary|IReadOnlyDictionary)<string,\\s*(.+)>$")


func _init(inventory: Dictionary, empty_proves_nothing := true) -> void:
	_types = inventory.payloadTypes
	_enums = inventory.payloadEnums
	_empty_proves_nothing = empty_proves_nothing


## What is wrong with the body; empty when nothing is.
func judge(type_name: String, body: Variant, path: String) -> PackedStringArray:
	_problems = PackedStringArray()
	_object(type_name, body, path)
	return _problems


func _object(type_name: String, value: Variant, path: String) -> void:
	if not _types.has(type_name):
		_problems.append("%s: the inventory has no type %s" % [path, type_name])
		return
	if not value is Dictionary:
		_problems.append("%s: %s binds from an object" % [path, type_name])
		return
	var fields: Dictionary = seen.get_or_add(type_name, {})
	for key: String in value:
		var found: Array = _types[type_name].properties \
				.filter(func(property: Dictionary) -> bool: return property.name == key)
		if found.is_empty():
			_problems.append("%s.%s: %s has no such field" % [path, key, type_name])
		elif value[key] == null:
			if not found[0].nullable:
				_problems.append("%s.%s: null" % [path, key])
		else:
			fields[key] = true
			_value(found[0].type, value[key], "%s.%s" % [path, key])


func _value(declared: String, value: Variant, path: String) -> void:
	var type := declared.strip_edges().trim_suffix("?")
	var list := _list.search(type)
	var map := _map.search(type)
	if type == "string":
		_expect(value is String, declared, value, path)
	elif type in INTEGER_TYPES or _enums.has(type):
		_expect(value is int, declared, value, path)
	elif type in FRACTIONAL_TYPES:
		_expect(value is int or value is float, declared, value, path)
	elif type == "bool":
		_expect(value is bool, declared, value, path)
	elif list != null:
		_expect(value is Array, declared, value, path)
		if value is Array:
			if value.is_empty() and _empty_proves_nothing:
				_problems.append(path + ": an empty array proves nothing")
			for i in value.size():
				_value(list.get_string(1) + list.get_string(2), value[i], "%s[%d]" % [path, i])
	elif map != null:
		_expect(value is Dictionary, declared, value, path)
		if value is Dictionary and map.get_string(1).trim_suffix("?") not in ["object", "JsonElement", "JsonNode"]:
			if value.is_empty() and _empty_proves_nothing:
				_problems.append(path + ": an empty map proves nothing")
			for key: String in value:
				_value(map.get_string(1), value[key], "%s.%s" % [path, key])
	elif _types.has(type):
		_object(type, value, path)
	else:
		_problems.append("%s: teach the judge the C# type %s" % [path, declared])


func _expect(right: bool, declared: String, value: Variant, path: String) -> void:
	if not right:
		_problems.append("%s: sent %s, the server declares %s" % [path, var_to_str(value).left(40), declared])

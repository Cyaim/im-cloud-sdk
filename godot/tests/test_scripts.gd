extends "support/api_test_case.gd"
## Rules for the scripts themselves, which nothing else would report.

const ADDON_DIR := "res://addons/cyaim_im"


static func scripts_in(dir: String) -> Array[String]:
	var paths: Array[String] = []
	for file in DirAccess.get_files_at(dir):
		# plugin.gd extends an editor class.
		if file.ends_with(".gd") and file != "plugin.gd":
			paths.append(dir.path_join(file))
	return paths


## Every method, property and signal the engine gives a class.
static func built_in_names(native: StringName) -> Dictionary:
	# Part of every object, but in no list.
	var names := {"script": true, "free": true}
	for list: Array in [ClassDB.class_get_method_list(native), ClassDB.class_get_property_list(native),
			ClassDB.class_get_signal_list(native)]:
		for member: Dictionary in list:
			names[member.name] = true
	return names


## The names of ours that the engine has taken. Those with an underscore are callbacks, meant to be replaced.
static func taken_names(script: GDScript, native: StringName) -> Array:
	var built_in := built_in_names(native)
	var taken := []
	for list: Array in [script.get_script_method_list(), script.get_script_property_list(),
			script.get_script_signal_list()]:
		for member: Dictionary in list:
			if not member.name.begins_with("_") and built_in.has(member.name):
				taken.append(member.name)
	return taken


## `conv.get` is `get_conversation` because of this. Godot reports a clash as a warning that a project can
## turn off, and calls through the engine then still reach the built-in one.
func test_no_member_has_the_name_of_a_built_in_one() -> void:
	open()
	for space: String in client.get_script().get_script_property_list() \
			.map(func(property: Dictionary) -> String: return property.name):
		if client.get(space) is RefCounted and not space.begins_with("_"):
			check(client.get(space).get_script().get_script_method_list().size() > 1, space)
	for path in scripts_in(ADDON_DIR):
		var script: GDScript = load(path)
		check_eq(taken_names(script, script.get_instance_base_type()), [], path)
	check_eq(client.get_script().get_instance_base_type(), &"Node")


func test_the_check_for_built_in_names_can_see_a_clash() -> void:
	var clash := GDScript.new()
	clash.source_code = "extends Node\n@warning_ignore('native_method_override')\nfunc get(_name: StringName) -> Variant:\n" \
			+ "\treturn null\nfunc conversation() -> void:\n\tpass\n"
	check_eq(clash.reload(), OK)
	check_eq(taken_names(clash, &"Node"), ["get"])
	for name: String in ["get", "connect", "script", "name", "ready"]:
		check(built_in_names(&"Node").has(name), name)


## Up to 4.7.2 Godot can crash while it exits: GDScriptLanguage::finish() walks the scripts that are left, and
## goes on to one that the script before it has just taken down with it. A script with a static var is always
## left, so it must not be holding any other script.
func test_a_script_with_a_static_var_holds_no_other_script() -> void:
	var static_var := RegEx.create_from_string("(?m)^\\s*(@\\S+ )*static var ")
	var other_script := RegEx.create_from_string("preload\\(|(?m)^\\s*class |^extends \"")
	check(static_var.search("static var a := 0") != null and other_script.search("class A:") != null, "the patterns")
	for path in scripts_in(ADDON_DIR) + scripts_in("res://tests") + scripts_in("res://tests/support"):
		var source := FileAccess.get_file_as_string(path)
		if static_var.search(source) != null:
			check(other_script.search(source) == null, path)


## The debug warning about unknown request fields reads ImModels, written by hand. It must name exactly the
## fields the server declares, for each endpoint as it is really called.
func test_the_unknown_field_warning_knows_each_request_of_the_inventory() -> void:
	open()
	var compared := 0
	for endpoint: Dictionary in inventory().endpoints:
		var method := method_for(endpoint.target)
		if endpoint.requestType == null:
			continue
		engine_log.take_warnings()
		begin(method, [{"noSuchField": 1}])
		var warnings: PackedStringArray = engine_log.take_warnings()
		check_eq(warnings.size(), 1, "warnings for " + endpoint.target)
		if warnings.size() != 1:
			continue
		var listed := Array(warnings[0].get_slice("Fields: ", 1).split(", ", false))
		var expected := declared(endpoint.requestType).filter(func(field: String) -> bool:
			return field not in OMITTED.get(endpoint.requestType, []))
		listed.sort()
		expected.sort()
		check_eq(listed, expected, endpoint.target)
		compared += 1
	check(compared > 80, "only %d endpoints compared" % compared)


## The warning follows the type of a field into nested objects, so those have to be right as well.
func test_models_nest_the_types_the_server_nests() -> void:
	var shapes: Dictionary = (ImModels as GDScript).get_script_constant_map()
	var word := RegEx.create_from_string("\\w+")
	var nested := 0
	for type_name: String in shapes:
		var server_name: String = SERVER_NAMES.get(type_name, type_name)
		if not inventory().payloadTypes.has(server_name):
			continue
		for property: Dictionary in inventory().payloadTypes[server_name].properties:
			if not shapes[type_name].has(property.name):
				continue
			var ours: String = shapes[type_name][property.name]
			var expected := []
			for found in word.search_all(property.type):
				if inventory().payloadTypes.has(found.get_string()):
					expected.append(found.get_string())
			var listed := word.search_all(ours) \
					.map(func(found: RegExMatch) -> String: return found.get_string()) \
					.filter(func(name: String) -> bool: return shapes.has(name)) \
					.map(func(name: String) -> String: return SERVER_NAMES.get(name, name))
			check_eq(listed, expected, "%s.%s" % [type_name, property.name])
			nested += expected.size()
	check(nested > 10, "only %d nested types" % nested)

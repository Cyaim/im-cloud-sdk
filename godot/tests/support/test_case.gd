extends RefCounted
## Base class of every test file.

var failures := PackedStringArray()
var checks := 0
## Set by the runner. A test that expects an engine error or warning takes it from here.
var engine_log: RefCounted


func after_each() -> void:
	pass


func check(condition: bool, what: String) -> void:
	checks += 1
	if not condition:
		failures.append(what)


## Strict about types: 1 and 1.0 are different, on the wire and here.
func check_eq(actual: Variant, expected: Variant, what := "") -> void:
	checks += 1
	if typeof(actual) != typeof(expected) or actual != expected:
		failures.append("%sexpected %s, got %s" % [
				what + ": " if what else "", var_to_str(expected), var_to_str(actual)])


## A file of the SDK repository, which holds this project in its godot/ folder.
static func read_sdk_file(path: String) -> String:
	return FileAccess.get_file_as_string(
			ProjectSettings.globalize_path("res://").path_join("..").simplify_path().path_join(path))

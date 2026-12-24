extends Logger
## Collects engine and script errors. GDScript has no exceptions: a function that hits an error just
## stops, so without this a test that broke half way would count as passed.

var _errors := PackedStringArray()
var _mutex := Mutex.new()


func _log_error(_function: String, file: String, line: int, code: String, rationale: String,
		_editor_notify: bool, error_type: int, _backtraces: Array[ScriptBacktrace]) -> void:
	if error_type == ERROR_TYPE_WARNING:
		return
	_mutex.lock()
	_errors.append("%s:%d %s" % [file, line, rationale if rationale else code])
	_mutex.unlock()


func take() -> PackedStringArray:
	_mutex.lock()
	var errors := _errors
	_errors = PackedStringArray()
	_mutex.unlock()
	return errors

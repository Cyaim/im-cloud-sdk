extends Logger
## Collects engine and script errors. GDScript has no exceptions: a function that hits an error just
## stops, so without this a test that broke half way would count as passed.

var _errors := PackedStringArray()
var _warnings := PackedStringArray()
var _mutex := Mutex.new()


func _log_error(_function: String, file: String, line: int, code: String, rationale: String,
		_editor_notify: bool, error_type: int, _backtraces: Array[ScriptBacktrace]) -> void:
	var text := rationale if rationale else code
	_mutex.lock()
	if error_type == ERROR_TYPE_WARNING:
		_warnings.append(text)
	else:
		_errors.append("%s:%d %s" % [file, line, text])
	_mutex.unlock()


func take() -> PackedStringArray:
	_mutex.lock()
	var errors := _errors
	_errors = PackedStringArray()
	_mutex.unlock()
	return errors


func take_warnings() -> PackedStringArray:
	_mutex.lock()
	var warnings := _warnings
	_warnings = PackedStringArray()
	_mutex.unlock()
	return warnings

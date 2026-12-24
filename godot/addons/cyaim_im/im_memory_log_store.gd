class_name ImMemoryLogStore
extends "im_log_store.gd"
## The default log store: the newest lines, lost when the application closes.

var _capacity: int
var _lines := []


func _init(capacity := 2000) -> void:
	_capacity = capacity


func append(lines: Array) -> bool:
	_lines.append_array(lines)
	if _lines.size() > _capacity:
		_lines = _lines.slice(_lines.size() - _capacity)
	return true


func read() -> Variant:
	return _lines.duplicate()


func clear() -> bool:
	_lines = []
	return true

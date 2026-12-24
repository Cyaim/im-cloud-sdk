class_name ImMemoryCursorStore
extends "im_cursor_store.gd"
## Forgets everything when the process ends, so messages that arrive while the application is not running
## are never delivered. For tests and throwaway sessions; the SDK warns when it is used.

var _snapshot := empty_snapshot()


func load() -> Variant:
	return _snapshot


func save(snapshot: Dictionary) -> bool:
	_snapshot = snapshot
	return true

class_name ImLog
extends RefCounted
## The SDK's log, reached as `ImClient.log`. It is uploaded only when the operator of the application asks
## for this device's log. Your own lines are welcome in it.

const _LogStore := preload("im_log_store.gd")
const _MemoryLogStore := preload("im_memory_log_store.gd")
const _Timers := preload("im_timers.gd")

const FLUSH_INTERVAL_MS := 2000

var _store: _LogStore
var _timers: _Timers
var _timer := 0
var _pending := []
var _failed := false


## Without `timers`, lines wait for flush() or read().
func _init(store: _LogStore = null, timers: _Timers = null) -> void:
	_store = store if store != null else _MemoryLogStore.new()
	_timers = timers


## Whether the lines are lost when the application closes. Decided by what the store is, not by asking it.
func is_volatile() -> bool:
	return _store is _MemoryLogStore


## The store has failed at least once.
func has_failed() -> bool:
	return _failed


func write(level: String, text: String) -> void:
	_pending.append({"t": int(Time.get_unix_time_from_system() * 1000.0), "level": level, "msg": text})
	if _timer == 0 and _timers != null:
		_timer = _timers.set_timeout(flush, FLUSH_INTERVAL_MS)


func debug(text: String) -> void:
	write("debug", text)


func info(text: String) -> void:
	write("info", text)


func warn(text: String) -> void:
	write("warn", text)


func error(text: String) -> void:
	write("error", text)


## Coroutine.
func flush() -> void:
	if _timer != 0:
		_timers.clear_timeout(_timer)
		_timer = 0
	if _pending.is_empty():
		return
	var lines := _pending
	_pending = []
	if not await _store.append(lines):
		_failed = true


## Coroutine. Every line, oldest first. Empty when the store cannot be read.
func read() -> Array:
	await flush()
	var lines: Variant = await _store.read()
	if lines is Array:
		return lines
	_failed = true
	return []


## Coroutine.
func clear() -> void:
	_pending = []
	if not await _store.clear():
		_failed = true


## The lines as uploaded, one each: `2025-10-22T08:00:00.000Z INFO  connected`.
static func render(lines: Array) -> String:
	var rendered := PackedStringArray()
	for line: Dictionary in lines:
		var ms: int = line.t
		rendered.append("%s.%03dZ %-5s %s" % [Time.get_datetime_string_from_unix_time(floori(ms / 1000.0)),
				posmod(ms, 1000), str(line.level).to_upper(), line.msg])
	return "\n".join(rendered)

class_name ImCursors
extends RefCounted
## Internal. Two positions per conversation, and the only code that writes the store (CONTRACT §5).
##
## - delivered: the highest seq handed to the application by this process. Memory only.
## - committed: the highest seq the application said it has stored. Saved, and reported to the server.
##
## One number cannot be both: a message that reached a listener is still only in memory, which is
## exactly what a crash loses.
##
## Between them runs the mark: every seq up to it was handed over, or is hidden from this user. Unlike
## delivered it never passes a hole. "No mark" and "a mark at 0" are different answers: with the first,
## any seq starts the mark; with the second, 1 is owed.

const _Call := preload("im_call.gd")
const _Code := preload("im_error_code.gd")
const _Error := preload("im_error.gd")
const _Json := preload("im_json.gd")
const _MemoryStore := preload("im_memory_cursor_store.gd")
const _Result := preload("im_result.gd")
const _Store := preload("im_cursor_store.gd")
const _Timers := preload("im_timers.gd")

const _WRITE_RETRY_FLOOR_MS := 1000
const _WRITE_RETRY_MAX_MS := 30000

const NO_MARK := -1

## load() is over, whichever way it went.
signal load_finished
signal failed(error: _Error)

var _store: _Store
var _scope_key: String
var _flush_interval_ms: int
var _timers: _Timers

var _delivered := {}
var _committed := {}
var _marks := {}
## Commits above the mark. Held whole, not lowered to the mark: committing past a hole would make the
## next cold start resume above it, and nothing could ask for it again.
var _held_commits := {}
var _conversation_cursor := 0

var _load_started := false
var _load_done := false
var _load_failed := false
var _foreign_scope_rejected := false
var _restored_count := 0

var _dirty := false
var _disposed := false
var _write_timer := 0
var _failed_writes := 0
var _is_writing := false
## The write after the one in progress. Everybody who asks for a flush meanwhile shares it.
var _next_write: _Call = null

## Set to itself while the store is working, which may outlast the client.
var _keep_alive: RefCounted = null


func _init(store: _Store, scope_key: String, flush_interval_ms: int, timers: _Timers) -> void:
	_store = store
	_scope_key = scope_key
	_flush_interval_ms = maxi(0, flush_interval_ms)
	_timers = timers


# -------------------------------------------------------------------- reading

func is_loaded() -> bool:
	return _load_done


## The store exists but could not be read. For the rest of this process nothing is adopted, committed or
## written: treating it as a new install would skip messages the user is owed (CONTRACT §5.8).
func has_load_failed() -> bool:
	return _load_failed


func is_foreign_scope_rejected() -> bool:
	return _foreign_scope_rejected


func get_restored_count() -> int:
	return _restored_count


func get_conversation_cursor() -> int:
	return _conversation_cursor


func delivered_seq(conversation_id: String) -> int:
	return _delivered.get(conversation_id, 0)


func committed_seq(conversation_id: String) -> int:
	return _committed.get(conversation_id, 0)


## NO_MARK when nothing is known about the conversation.
func mark_of(conversation_id: String) -> int:
	return _marks.get(conversation_id, _committed.get(conversation_id, NO_MARK))


## Whether the conversation is anything but first sight.
func knows(conversation_id: String) -> bool:
	return mark_of(conversation_id) != NO_MARK


## Where a new connection resumes from. Not the committed position: that would hand everything not yet
## committed over again each time the network blinks.
func baseline_seq(conversation_id: String) -> int:
	return maxi(committed_seq(conversation_id), mark_of(conversation_id))


## A copy, safe to give away.
func snapshot() -> Dictionary:
	return {
		"convSeqs": _committed.duplicate(),
		"conversationCursor": _conversation_cursor,
		"scope": _scope_key,
	}


# -------------------------------------------------------------------- loading

## Coroutine. Reads the store, once per process however often it is called.
func load_once() -> void:
	if _load_done:
		return
	if _load_started:
		await load_finished
		return
	_load_started = true
	_keep_alive = self

	if _store.get_script() == _MemoryStore:
		push_warning("[im] ImMemoryCursorStore keeps no cursors after the process ends: messages that "
				+ "arrive while the application is not running are never delivered (CONTRACT §5.3)")
	_restore(await _store.load())

	# Not a moment earlier. A commit made before this point would have been written as a snapshot
	# holding one conversation, over a store that holds all of them.
	_load_done = true
	_keep_alive = null
	await flush()
	load_finished.emit()


func _restore(loaded: Variant) -> void:
	var problem := _problem_with(loaded)
	if problem:
		_load_failed = true
		_fail("im.cursorStore.load", "the cursor store could not be read, so this process neither "
				+ "adopts nor saves any position: " + problem)
		return

	var scope: Variant = loaded.get("scope")
	if scope is String and scope != _scope_key:
		_foreign_scope_rejected = true
		push_warning("[im] the cursor store belongs to '%s' and this session is '%s': starting clean. "
				% [scope, _scope_key] + "Use one store per account (CONTRACT §5.3)")
		return

	for conversation_id: String in loaded.convSeqs:
		var seq := _Json.as_long(loaded.convSeqs[conversation_id])
		# The application may have committed before connecting. Commits only move forward.
		_committed[conversation_id] = maxi(seq, committed_seq(conversation_id))
		_delivered[conversation_id] = maxi(seq, delivered_seq(conversation_id))
	_restored_count = loaded.convSeqs.size()
	_conversation_cursor = _Json.as_long(loaded.get("conversationCursor"))


## Empty when `loaded` is a snapshot. Damage has to be told from a new install.
static func _problem_with(loaded: Variant) -> String:
	if loaded is int:
		return error_string(loaded)
	if not loaded is Dictionary or not loaded.get("convSeqs") is Dictionary:
		return "it returned no snapshot"
	for conversation_id: Variant in loaded.convSeqs:
		if not conversation_id is String or _Json.as_long(loaded.convSeqs[conversation_id], -1) < 0:
			return "the position of %s is not a number" % conversation_id
	if _Json.as_long(loaded.get("conversationCursor", 0), -1) < 0:
		return "conversationCursor is not a number"
	return ""


# --------------------------------------------------------------------- moving

## Before every `conn.sync`. The live path may have carried delivered past a hole; left there, the
## repair of that hole would look like a duplicate.
func reset_delivered_to_baseline() -> void:
	_delivered.clear()
	for known: Dictionary in [_committed, _marks]:
		for conversation_id: String in known:
			_delivered[conversation_id] = baseline_seq(conversation_id)


func mark_delivered(conversation_id: String, seq: int) -> void:
	if seq <= 0:
		return
	_delivered[conversation_id] = maxi(seq, delivered_seq(conversation_id))
	var mark := mark_of(conversation_id)
	if mark == NO_MARK or seq == mark + 1:
		_move_mark(conversation_id, seq)


## The server answered from_seq..through_seq in full, so what it left out is hidden, not missing. A range
## that starts above a hole does not move the mark over it.
func mark_range_received(conversation_id: String, from_seq: int, through_seq: int) -> void:
	var mark := mark_of(conversation_id)
	if mark == NO_MARK or from_seq > mark + 1 or through_seq <= mark:
		return
	_delivered[conversation_id] = maxi(through_seq, delivered_seq(conversation_id))
	_move_mark(conversation_id, through_seq)


## The application has stored everything up to `seq`. A lower seq than before is ignored.
func commit(conversation_id: String, seq: int) -> void:
	if _load_failed or seq <= committed_seq(conversation_id):
		return
	var mark := mark_of(conversation_id)
	if mark == NO_MARK:
		# There is no mark to be above: the application knows this position from its own database. Held,
		# the coming run would take the conversation for first sight and skip to the newest message.
		_delivered[conversation_id] = maxi(seq, delivered_seq(conversation_id))
	elif seq > mark:
		_held_commits[conversation_id] = maxi(seq, _held_commits.get(conversation_id, 0))
		return
	_committed[conversation_id] = seq
	_schedule_write()


## Coroutine. First sight of these conversations, `id -> seq`: start from the server's position instead
## of replaying a history nobody has seen. Returns after the write. If that were lost, the next cold
## start would adopt a newer position and skip everything in between.
func adopt(positions: Dictionary) -> void:
	if _load_failed or positions.is_empty():
		return
	for conversation_id: String in positions:
		var seq := maxi(0, positions[conversation_id])
		_committed[conversation_id] = seq
		_delivered[conversation_id] = seq
		_move_mark(conversation_id, seq)
	_dirty = true
	await flush()


## Gives up on everything up to `seq`. The caller must tell the application to reload.
func skip_to(conversation_id: String, seq: int) -> void:
	if _load_failed or seq <= 0:
		return
	_delivered[conversation_id] = maxi(seq, delivered_seq(conversation_id))
	if seq > committed_seq(conversation_id):
		_committed[conversation_id] = seq
		_schedule_write()
	_move_mark(conversation_id, maxi(seq, mark_of(conversation_id)))


## Only for a `conn.sync` run that read every page and settled every repair. The server never again lists
## a conversation older than this.
func complete_run(max_updated_at: int) -> void:
	if _load_failed or max_updated_at <= _conversation_cursor:
		return
	_conversation_cursor = max_updated_at
	_schedule_write()


func _move_mark(conversation_id: String, seq: int) -> void:
	_marks[conversation_id] = seq
	var held: int = _held_commits.get(conversation_id, 0)
	if held == 0 or held > seq:
		return
	_held_commits.erase(conversation_id)
	if not _load_failed and held > committed_seq(conversation_id):
		_committed[conversation_id] = held
		_schedule_write()


# -------------------------------------------------------------------- writing

## Coroutine. Returns when everything up to now is stored, or the attempt has failed.
func flush() -> void:
	_timers.clear_timeout(_write_timer)
	_write_timer = 0
	if _next_write == null:
		_next_write = _Call.new()
	var write := _next_write
	if not _is_writing:
		_run_writes()
	await write.wait()


## The last write, tried once. After it a closed client must stay away from the store, or it would write
## its old snapshot over what its successor has saved.
func dispose() -> void:
	if _disposed:
		return
	flush()
	_disposed = true
	_timers.clear_timeout(_write_timer)
	_write_timer = 0


func reopen() -> void:
	_disposed = false


func is_disposed() -> bool:
	return _disposed


func _schedule_write() -> void:
	_dirty = true
	if _flush_interval_ms == 0:
		flush()
	elif _write_timer == 0:
		_write_timer = _timers.set_timeout(flush, _flush_interval_ms)


## One at a time, so that an older snapshot can never land on a newer one.
func _run_writes() -> void:
	_is_writing = true
	while _next_write != null:
		var write := _next_write
		_next_write = null
		await _write()
		write.settle(_Result.success())
	_is_writing = false


func _write() -> void:
	if not _dirty or _load_failed or not _load_done:
		return
	_dirty = false
	_keep_alive = self
	# A Variant, because a store's function stopped by a script error returns nothing.
	var saved: Variant = await _store.save(snapshot())
	_keep_alive = null
	if saved is bool and saved:
		_failed_writes = 0
		return

	_dirty = true
	_failed_writes += 1
	_schedule_write_retry()
	_fail("im.cursorStore.save", "the cursor store could not save")


## This write may be the only one for a long time, so waiting for the next is not enough.
func _schedule_write_retry() -> void:
	if _disposed or _write_timer != 0:
		return
	var base := _flush_interval_ms if _flush_interval_ms > 0 else _WRITE_RETRY_FLOOR_MS
	var delay := mini(_WRITE_RETRY_MAX_MS, base * (1 << mini(_failed_writes - 1, 16)))
	_write_timer = _timers.set_timeout(flush, delay)


func _fail(target: String, message: String) -> void:
	failed.emit(_Error.new(_Code.InternalError, message, "", target))

class_name ImDelivery
extends RefCounted
## Internal. Everything between a message frame and the application: noticing a skipped `seq`, fetching
## what is missing before handing over what revealed it, and catching up after every connect
## (CONTRACT §5). ImClient calls the hooks below and forwards the signals.

const _Backoff := preload("im_backoff.gd")
const _Call := preload("im_call.gd")
const _Code := preload("im_error_code.gd")
const _Connection := preload("im_connection.gd")
const _Cursors := preload("im_cursors.gd")
const _Error := preload("im_error.gd")
const _Json := preload("im_json.gd")
const _Options := preload("im_client_options.gd")
const _Result := preload("im_result.gd")
const _Scope := preload("im_cursor_scope.gd")
const _Timers := preload("im_timers.gd")

## Bounds, so that a server that always says "more" cannot spin a client for ever.
const _MAX_REPAIR_PAGES := 64
const _MAX_RUN_PAGES := 100
## `msg.sync` returns no more than this whatever it is asked for.
const _SYNC_CEILING := 500

## What a repair came to (CONTRACT §5.6 step 9):
## SETTLED: nothing is owed. Answered in full, or given up with a reload event.
## RETRY: a failure that may pass. Tried again on this connection.
## HELD: refused until something outside this call changes. Left for the next connection.
enum Repair { SETTLED, RETRY, HELD }

signal message_ready(message: Dictionary)
signal needs_reload(conversation_id: String)
signal failed(error: _Error)


## A failed repair waiting for its next try, one per conversation.
class Retry:
	var attempt := 1
	## The highest seq any of the failed repairs wanted.
	var to_seq: int
	## 0 while the retry is running.
	var timer := 0
	var last_error: _Error
	var is_reported := false


var _connection: _Connection
var _options: _Options
var _cursors: _Cursors
var _timers: _Timers
var _random: Callable

var _preparing: Array[_Call] = []

## id -> Array of [work, call], the first one running. What touches one conversation's cursors runs in
## turn: a live message waits behind the repair before it. Different conversations do not wait.
var _queues := {}
var _retries := {}
## Counts connections, and with them `conn.sync` runs. A retry or a run of an older one stops.
var _epoch := 0

## Set to itself while anything runs, which may be waiting for a store that outlasts the client.
var _keep_alive: RefCounted = null
var _running := 0


func _init(connection: _Connection, options: _Options) -> void:
	_connection = connection
	_options = options
	_timers = connection.get_timers()
	_random = options.random if options.random.is_valid() else randf
	_cursors = _Cursors.new(options.cursor_store,
			_Scope.key(options.endpoint, options.app_id, options.user_id),
			options.cursor_flush_interval_ms, _timers)
	_cursors.failed.connect(failed.emit)
	_cursors.load_finished.connect(_settle_preparing.bind(_Result.success()))


func get_cursors() -> _Cursors:
	return _cursors


## Before every connect. Reads the cursor store, once. Cancelled when dispose() comes first.
func prepare() -> _Call:
	var call := _Call.new()
	if _options.cursor_store == null:
		call.settle(_Result.failure(_Error.new(_Code.InvalidArgument,
				"ImClientOptions.cursor_store is not set: use ImFileCursorStore.for_account(), your own "
				+ "ImCursorStore, or ImMemoryCursorStore to go without")))
	elif _cursors.is_loaded():
		call.settle(_Result.success())
	else:
		_preparing.append(call)
		_cursors.load_once()
	return call


## Before every connect, after prepare(). Undoes dispose().
func reopen() -> void:
	_cursors.reopen()


func on_open() -> void:
	_epoch += 1
	_enter()
	await _run(_epoch)
	_leave()


## The connection has left the open state. The next run resets to the mark and lists what is still owed,
## so a retry carried over would only race it.
func on_connection_lost() -> void:
	for retry: Retry in _retries.values():
		_timers.clear_timeout(retry.timer)
	_retries.clear()


func handle_message(raw: Dictionary) -> void:
	var message := normalize(raw)
	# A chat-room or transient message was never stored: it has no position, so it can neither be a
	# duplicate nor reveal a gap, and it waits for nothing.
	var conversation_id := _id(message)
	if message.seq <= 0 or conversation_id.is_empty():
		message_ready.emit(message)
		return
	_enqueue(conversation_id, _deliver_live.bind(message))


## The reply to this device's own `msg.send`. Its seq counts as received but not as committed: only the
## application knows when it has stored the message. The typed send must call this; `invoke` must not.
func remember_own_send(reply: Dictionary) -> void:
	var conversation_id := _id(reply)
	var seq := _Json.as_long(reply.get("seq"))
	if seq > 0 and not conversation_id.is_empty():
		_enqueue(conversation_id, _advance_to.bind(conversation_id, seq))


## The application is going to the background and may be killed there.
func suspend() -> void:
	if not _cursors.is_disposed():
		_cursors.flush()


## The application disconnected. Writes what is pending. Idempotent.
func dispose() -> void:
	on_connection_lost()
	_cursors.dispose()
	_settle_preparing(_Result.cancellation())


## Gives the fields the SDK computes with their real types; the server may write a number as a string.
static func normalize(raw: Dictionary) -> Dictionary:
	var message := raw.duplicate()
	message["messageId"] = _Json.as_id(raw.get("messageId"))
	for field: String in ["seq", "sendTime", "createTime"]:
		message[field] = _Json.as_long(raw.get(field))
	return message


# ------------------------------------------------------------------- live path

func _deliver_live(message: Dictionary) -> void:
	if await _advance_to(message.conversationId, message.seq):
		message_ready.emit(message)


## Brings a conversation up to a seq learned live, and says whether that seq is new.
func _advance_to(conversation_id: String, seq: int) -> bool:
	if not _cursors.knows(conversation_id):
		# On disk before anybody sees the message. Without the entry the next cold start would take the
		# conversation for new and skip what arrived in between.
		await _cursors.adopt({conversation_id: seq - 1})

	var next := _cursors.delivered_seq(conversation_id) + 1
	if seq < next:
		return false
	if seq > next and _cursors.knows(conversation_id):
		# Whatever comes of it the message is handed over. The mark still knows about the hole.
		await _repair(conversation_id, next, seq - 1)
	_cursors.mark_delivered(conversation_id, seq)
	return true


## Runs `work` after everything queued earlier for this conversation. The call settles with what it
## returned.
func _enqueue(conversation_id: String, work: Callable) -> _Call:
	var call := _Call.new()
	if _queues.has(conversation_id):
		_queues[conversation_id].append([work, call])
	else:
		_queues[conversation_id] = [[work, call]]
		_work_off(conversation_id)
	return call


func _work_off(conversation_id: String) -> void:
	_enter()
	var queue: Array = _queues[conversation_id]
	while not queue.is_empty():
		var outcome: Variant = await queue[0][0].call()
		queue.pop_front()[1].settle(_Result.success(outcome))
	_queues.erase(conversation_id)
	_leave()


# --------------------------------------------------------------------- repair

## Every repair goes through here, whoever found the gap. Only from inside the conversation's queue.
func _repair(conversation_id: String, from_seq: int, to_seq: int) -> Repair:
	var epoch := _epoch
	var result := await _fetch_range(conversation_id, from_seq, to_seq)
	var outcome := _outcome_of(result)
	if outcome == Repair.RETRY:
		_schedule_retry(conversation_id, to_seq, epoch, result.error)
	return outcome


static func _outcome_of(result: _Result) -> Repair:
	if result.ok:
		return Repair.SETTLED
	return Repair.HELD if _Error.is_held_for_repair_code(result.error.code) else Repair.RETRY


## Fetches the range and hands it over. Succeeds once nothing in it is owed any more; fails with an error
## that is worth another attempt, now or later.
func _fetch_range(conversation_id: String, from_seq: int, to_seq: int) -> _Result:
	if to_seq < from_seq:
		return _Result.success()
	if to_seq - from_seq + 1 > _options.max_auto_repair_seq:
		return _give_up(conversation_id, to_seq)

	var cursor := from_seq
	for _page in _MAX_REPAIR_PAGES:
		var limit := mini(to_seq - cursor + 1, _SYNC_CEILING)
		var result := await _connection.request("msg.sync", {
			"conversationId": conversation_id,
			"fromSeq": cursor,
			"toSeq": to_seq,
			"limit": limit,
			"ascending": true,
		}).wait()
		if not result.ok:
			var code := result.error.code
			if _Error.is_held_for_repair_code(code) or _Error.is_retryable_code(code):
				return result
			# Refused for good, as after being removed from a group.
			return _give_up(conversation_id, to_seq)

		var highest := _hand_over(conversation_id, _list(result.data, "messages"))
		if not _has_more(result.data):
			_cursors.mark_range_received(conversation_id, cursor, to_seq)
			return _Result.success()

		# hasMore is decided before messages hidden from this user are taken out, so a short page, even
		# an empty one, is not the end.
		if highest == 0:
			# The page held `limit` rows, all hidden.
			highest = cursor + limit - 1
		elif highest < cursor:
			# The same page again.
			break
		_cursors.mark_range_received(conversation_id, cursor, highest)
		cursor = highest + 1
		if cursor > to_seq:
			return _Result.success()
	return _give_up(conversation_id, to_seq)


## Returns the highest seq in the page, 0 for an empty one.
func _hand_over(conversation_id: String, page: Array) -> int:
	var highest := 0
	for raw: Variant in page:
		if not raw is Dictionary:
			continue
		var message := normalize(raw)
		highest = maxi(highest, message.seq)
		# Judged by the mark. Delivered may already be past the hole this page fills.
		if message.seq > _cursors.mark_of(conversation_id):
			_cursors.mark_delivered(conversation_id, message.seq)
			message_ready.emit(message)
	return highest


## Too much to fetch, or refused for good. Moving the cursors without the event would leave a hole nobody
## mentions; the event without the move would ask for the same range for ever.
func _give_up(conversation_id: String, to_seq: int) -> _Result:
	_cursors.skip_to(conversation_id, to_seq)
	needs_reload.emit(conversation_id)
	return _Result.success()


# ---------------------------------------------------------------------- retry

func _schedule_retry(conversation_id: String, to_seq: int, epoch: int, error: _Error) -> void:
	# A repair that failed because its socket went away belongs to that socket.
	if epoch != _epoch or not _is_open():
		return
	if _retries.has(conversation_id):
		_retries[conversation_id].to_seq = maxi(to_seq, _retries[conversation_id].to_seq)
		return
	var retry := Retry.new()
	retry.to_seq = to_seq
	retry.last_error = error
	_retries[conversation_id] = retry
	_arm_retry(conversation_id, retry)


func _arm_retry(conversation_id: String, retry: Retry) -> void:
	retry.timer = _timers.set_timeout(_on_retry_due.bind(conversation_id, retry),
			_Backoff.repair_retry_delay(retry.attempt, _random))
	# There is no last attempt, so this is how the application hears that one conversation is stuck.
	if (not retry.is_reported
			and _Backoff.repair_retry_base(retry.attempt) >= _Backoff.REPAIR_RETRY_MAX_MS):
		retry.is_reported = true
		failed.emit(_Error.new(retry.last_error.code,
				"messages of %s up to seq %d are still missing after %d attempts (%s); still trying"
				% [conversation_id, retry.to_seq, retry.attempt, retry.last_error.message],
				retry.last_error.trace_id, "msg.sync"))


func _on_retry_due(conversation_id: String, retry: Retry) -> void:
	retry.timer = 0
	_enqueue(conversation_id, _run_retry.bind(conversation_id, retry))


func _run_retry(conversation_id: String, retry: Retry) -> void:
	if _retries.get(conversation_id) != retry:
		return
	# The range as it is now, not as it was when the repair failed: live messages may have widened it,
	# and after a failed run delivered is still below the hole.
	var to_seq := maxi(_cursors.delivered_seq(conversation_id), retry.to_seq)
	var result := await _fetch_range(conversation_id, _cursors.mark_of(conversation_id) + 1, to_seq)

	# Dropped with its connection while the request was out.
	if _retries.get(conversation_id) != retry:
		return
	if _outcome_of(result) == Repair.RETRY:
		retry.attempt += 1
		retry.last_error = result.error
		_arm_retry(conversation_id, retry)
	else:
		_retries.erase(conversation_id)


# ------------------------------------------------------------------ catching up

## The `conn.sync` run after every connect: asks what changed and repairs each conversation that has
## moved past this device (CONTRACT §5.6).
func _run(epoch: int) -> void:
	if _cursors.has_load_failed():
		return
	_cursors.reset_delivered_to_baseline()
	await _cursors.flush()

	var cursor: Variant = null
	var newest := 0
	var all_settled := true
	for _page in _MAX_RUN_PAGES:
		if epoch != _epoch:
			return
		var known := _cursors.snapshot()
		var body := {
			"convSeqs": known.convSeqs,
			"conversationCursor": known.conversationCursor,
			"limit": _options.sync_page_limit,
		}
		if cursor != null:
			body["cursor"] = cursor
		var result := await _connection.request("conn.sync", body).wait()
		if epoch != _epoch:
			return
		if not result.ok:
			# Cut short by the connection going away: ordinary, and the next run repeats it.
			if _is_open():
				failed.emit(result.error)
			return

		var conversations := _list(result.data, "conversations")
		for conversation: Variant in conversations:
			if conversation is Dictionary:
				newest = maxi(newest, _Json.as_long(conversation.get("updatedAt")))
		for owed: Array in await _find_owed(conversations):
			if epoch != _epoch:
				return
			var repaired := await _enqueue(owed[0], _repair.bindv(owed)).wait()
			all_settled = all_settled and repaired.data == Repair.SETTLED

		if not _has_more(result.data):
			# The list is sorted newest first, so this waits for the last page; and for every repair,
			# because the server never lists an older conversation again.
			if all_settled and epoch == _epoch:
				_cursors.complete_run(newest)
			return

		cursor = result.data.get("nextCursor")
		if cursor == null or str(cursor).is_empty():
			failed.emit(_Error.new(_Code.InternalError,
					"conn.sync said hasMore but gave no nextCursor", "", "conn.sync"))
			return


## Coroutine. Adopts the conversations never seen before and returns [id, from_seq, to_seq] for each one
## with something missing.
func _find_owed(conversations: Array) -> Array:
	var owed := []
	var first_seen := {}
	for conversation: Variant in conversations:
		if not conversation is Dictionary or _id(conversation).is_empty():
			continue
		var conversation_id := _id(conversation)
		var max_seq := _Json.as_long(conversation.get("maxSeq"))
		if not _cursors.knows(conversation_id):
			first_seen[conversation_id] = max_seq
			continue
		# The gapsFrom of the reply is no use here: the server knows only the committed position, which is
		# below what was handed over, and it says nothing at all when that position is 0.
		var from_seq := _cursors.baseline_seq(conversation_id) + 1
		if max_seq >= from_seq:
			owed.append([conversation_id, from_seq, max_seq])
	await _cursors.adopt(first_seen)
	return owed


# -------------------------------------------------------------------- helpers

func _settle_preparing(result: _Result) -> void:
	var calls := _preparing
	_preparing = []
	for call in calls:
		call.settle(result)


func _is_open() -> bool:
	return _connection.get_state() == _Connection.State.OPEN


func _enter() -> void:
	_running += 1
	_keep_alive = self


func _leave() -> void:
	_running -= 1
	if _running == 0:
		_keep_alive = null


static func _id(fields: Dictionary) -> String:
	var value: Variant = fields.get("conversationId")
	return value if value is String else ""


static func _list(data: Variant, field: String) -> Array:
	return data[field] if data is Dictionary and data.get(field) is Array else []


static func _has_more(data: Variant) -> bool:
	return data is Dictionary and data.get("hasMore") is bool and data.hasMore

extends "res://addons/cyaim_im/im_cursor_store.gd"
## Loads what was last saved, as a real one does, and records every save in order. Either call can be
## held open or made to fail.

signal load_released
signal save_released

var current: Dictionary
var load_count := 0
## Returned by load() instead of `current` when set.
var load_answer: Variant = null
var hold_load := false

## Snapshots handed to save(), including those that failed or are still held.
var attempts: Array[Dictionary] = []
## Snapshots that were stored.
var saves: Array[Dictionary] = []
var hold_saves := false
## Calls to save() that have not returned, and the most there ever were at once.
var in_flight := 0
var most_in_flight := 0
## How many of the next saves fail.
var failures := 0
## When set, only a snapshot that has this conversation can fail.
var fail_only_with := ""


func _init(conv_seqs := {}, conversation_cursor := 0) -> void:
	current = {"convSeqs": conv_seqs, "conversationCursor": conversation_cursor}


func load() -> Variant:
	load_count += 1
	if hold_load:
		await load_released
	return load_answer if load_answer != null else current.duplicate(true)


func save(snapshot: Dictionary) -> bool:
	var copy := snapshot.duplicate(true)
	attempts.append(copy)
	in_flight += 1
	most_in_flight = maxi(in_flight, most_in_flight)
	if hold_saves:
		await save_released
	in_flight -= 1
	if failures > 0 and (fail_only_with.is_empty() or copy.convSeqs.has(fail_only_with)):
		failures -= 1
		return false
	current = copy
	saves.append(copy)
	return true


## What a cold start would find. -1 when the conversation is not there.
func seq_of(conversation_id: String) -> int:
	return current.convSeqs.get(conversation_id, -1)

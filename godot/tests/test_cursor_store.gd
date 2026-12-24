extends "support/test_case.gd"
## The stores themselves. The file store has more to prove here than in TypeScript, where the rename is
## atomic on every platform.

const ImCursorScope := preload("res://addons/cyaim_im/im_cursor_scope.gd")
const ImCursorStore := preload("res://addons/cyaim_im/im_cursor_store.gd")
const ImFileCursorStore := preload("res://addons/cyaim_im/im_file_cursor_store.gd")
const ImMemoryCursorStore := preload("res://addons/cyaim_im/im_memory_cursor_store.gd")

const DIR := "user://test-cursor-store"
const PATH := DIR + "/nested/cursors.json"
const OLD := {"convSeqs": {"c1": 1}, "conversationCursor": 1, "scope": "h|a|u"}
const NEW := {"convSeqs": {"c1": 42, "群": 7}, "conversationCursor": 1767225600000, "scope": "h|a|u"}

var store := ImFileCursorStore.new(PATH)


func _init() -> void:
	after_each()


func after_each() -> void:
	for path in [PATH, PATH + ".tmp", DIR + "/nested", DIR]:
		if FileAccess.file_exists(path) or DirAccess.dir_exists_absolute(path):
			DirAccess.remove_absolute(path)


func _put(path: String, text: String) -> void:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	FileAccess.open(path, FileAccess.WRITE).store_string(text)


func test_round_trips_a_snapshot_and_keeps_integers() -> void:
	check_eq(store.load(), ImCursorStore.empty_snapshot(), "nothing stored yet")
	check(store.save(OLD), "the first save failed")
	check(store.save(NEW), "the second save failed")
	check_eq(var_to_str(ImFileCursorStore.new(PATH).load()), var_to_str(NEW))
	check(not FileAccess.file_exists(PATH + ".tmp"), "a temporary file is left")


func test_a_damaged_file_is_not_a_new_install() -> void:
	for text in ["", '{"convSeqs":{"c1"', "[]", "null"]:
		_put(PATH, text)
		check_eq(store.load(), ERR_FILE_CORRUPT, text)
		check_eq(ImFileCursorStore.new(PATH).load(), ERR_FILE_CORRUPT, "second start: " + text)


func test_killed_while_writing_keeps_the_previous_snapshot() -> void:
	store.save(OLD)
	_put(PATH + ".tmp", '{"convSeqs":{"c1"')
	check_eq(store.load(), OLD)
	check(store.save(NEW), "the leftover got in the way")
	check_eq(store.load(), NEW)


func test_killed_during_the_very_first_save_is_still_a_new_install() -> void:
	for text in ["", '{"convSeqs":{"c1"', '{"convSeqs":{"c1":1},"conversationCursor":1']:
		_put(PATH + ".tmp", text)
		check_eq(store.load(), ImCursorStore.empty_snapshot(), "first start: " + text)
		check(not FileAccess.file_exists(PATH + ".tmp"), "the leftover is still there: " + text)
		check_eq(ImFileCursorStore.new(PATH).load(), ImCursorStore.empty_snapshot(), "second start: " + text)
		check(store.save(NEW), "save failed: " + text)
		check_eq(ImFileCursorStore.new(PATH).load(), NEW, "third start: " + text)
		DirAccess.remove_absolute(PATH)


func test_a_leftover_never_outlives_the_real_file() -> void:
	# Deleting the file is how cursors are cleared. An older copy must not come back in its place.
	for leftover in ['{"convSeqs":{"c1"', JSON.stringify(OLD)]:
		store.save(NEW)
		_put(PATH + ".tmp", leftover)
		check_eq(store.load(), NEW, leftover)
		DirAccess.remove_absolute(store.get_file_path())
		check_eq(store.load(), ImCursorStore.empty_snapshot(), "came back: " + leftover)


func test_killed_between_deleting_and_renaming_keeps_the_new_snapshot() -> void:
	_put(PATH + ".tmp", JSON.stringify(NEW))
	check_eq(store.load(), NEW)
	check(FileAccess.file_exists(PATH), "the finished copy was not put in place")
	check(store.save(OLD), "save failed")
	check_eq(store.load(), OLD)


func test_a_save_never_writes_over_the_only_copy() -> void:
	_put(PATH + ".tmp", JSON.stringify(OLD))
	# A save that dies half way, seen from the next start.
	check_eq(store._finish_interrupted_save(), OK)
	_put(PATH + ".tmp", '{"conv')
	check_eq(store.load(), OLD)


func test_a_save_that_cannot_be_written_says_so() -> void:
	# A file where the directory should be.
	_put(DIR + "/nested", "")
	check(not store.save(NEW), "claimed to be saved")
	engine_log.take()


func test_each_account_has_its_own_file() -> void:
	var paths := {}
	for account: Array in [
		["wss://a.test/im", "app", "alice"], ["wss://b.test/im", "app", "alice"],
		["wss://a.test/im", "app2", "alice"], ["wss://a.test/im", "app", "Alice"],
		["wss://a.test/im", "app", "小明"], ["wss://a.test/im", "app", "小红"],
	]:
		var path: String = ImFileCursorStore.for_account.callv(account)._path
		check(path.begins_with("user://cyaim_im/cursors-"), path)
		check(path.get_file().is_valid_filename(), path)
		paths[path.to_lower()] = true
	check_eq(paths.size(), 6, "different files, on a file system that ignores case too")
	check_eq(ImFileCursorStore.for_account("wss://a.test/im", "app", "alice")._path,
			ImFileCursorStore.for_account("wss://a.test/other", "app", "alice")._path)


func test_the_scope_key_is_the_one_the_other_sdks_write() -> void:
	for expected: Array in [
		["wss://im.test/im", "im.test|demo|alice"],
		["wss://IM.test:443/im?x=1", "im.test|demo|alice"],
		["ws://im.test:80", "im.test|demo|alice"],
		["wss://im.test:8443", "im.test:8443|demo|alice"],
		["wss://user:secret@im.test/im", "im.test|demo|alice"],
		["not a url", "not a url|demo|alice"],
	]:
		check_eq(ImCursorScope.key(expected[0], "demo", "alice"), expected[1], expected[0])
	check_eq(ImCursorScope.key("wss://im.test", "demo", ""), "im.test|demo|*")


func test_the_memory_store_keeps_what_it_was_given_until_the_process_ends() -> void:
	var memory := ImMemoryCursorStore.new()
	check_eq(memory.load(), ImCursorStore.empty_snapshot())
	check(memory.save(NEW), "save failed")
	check_eq(memory.load(), NEW)

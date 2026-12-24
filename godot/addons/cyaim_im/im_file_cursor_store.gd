class_name ImFileCursorStore
extends "im_cursor_store.gd"
## One JSON file, normally under user://.
##
## A process killed at any moment loses at most the save it was in. The snapshot is written beside the real
## file and then renamed over it. Windows cannot replace a file in one step, so Godot deletes the old one
## first; load() picks up the finished copy if the process died in between.
##
## In a Web export user:// is copied to IndexedDB in the background after each frame that wrote to it. A
## tab closed before that copy ends loses the last write, which costs a repeated delivery for a
## commit, and the messages in between for a conversation seen for the first time.

const _Json := preload("im_json.gd")
const _Scope := preload("im_cursor_scope.gd")

var _path: String


## Use a different path for each account. for_account() does that for you.
func _init(path: String) -> void:
	_path = path


## A file of its own for each server, application and user. Pass the values the ImClientOptions has.
static func for_account(endpoint: String, app_id: String, user_id: String,
		directory := "user://cyaim_im") -> RefCounted:
	var key := _Scope.key(endpoint, app_id, user_id)
	return new(directory.path_join("cursors-%s.json" % _Scope.file_name(key)))


## Where the file is, for deleting it: with your messages, or because it is damaged.
func get_file_path() -> String:
	return _path


func load() -> Variant:
	if not OS.is_userfs_persistent():
		push_warning("[im] user:// is not persistent here (private browsing?): cursors will be lost")
	var error := _finish_interrupted_save()
	if error != OK:
		return error
	if FileAccess.file_exists(_path):
		return _read(_path)
	return empty_snapshot()


func save(snapshot: Dictionary) -> bool:
	var error := _save(_Json.encode(snapshot).to_utf8_buffer())
	if error != OK:
		push_warning("[im] could not write %s: %s" % [_path, error_string(error)])
	return error == OK


func _save(bytes: PackedByteArray) -> Error:
	var error := DirAccess.make_dir_recursive_absolute(_path.get_base_dir())
	if error == OK:
		error = _finish_interrupted_save()
	if error != OK:
		return error
	error = _write(_temporary_path(), bytes)
	if error != OK:
		DirAccess.remove_absolute(_temporary_path())
		return error
	return DirAccess.rename_absolute(_temporary_path(), _path)


## Leaves no temporary file behind: puts it in place when it is the only copy, deletes it otherwise.
func _finish_interrupted_save() -> Error:
	var temporary := _temporary_path()
	if not FileAccess.file_exists(temporary):
		return OK
	if not FileAccess.file_exists(_path):
		var snapshot: Variant = _read(temporary)
		if snapshot is Dictionary:
			return DirAccess.rename_absolute(temporary, _path)
		if snapshot != ERR_FILE_CORRUPT:
			# Unreadable just now, so nobody knows what it holds.
			return snapshot
		# The real file is only ever deleted once this one is complete. So there never was a real one: the
		# very first save was cut short, and nothing has been stored yet.
	DirAccess.remove_absolute(temporary)
	return OK


func _temporary_path() -> String:
	return _path + ".tmp"


static func _read(path: String) -> Variant:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return FileAccess.get_open_error()
	var snapshot: Variant = _Json.decode(file.get_buffer(file.get_length()).get_string_from_utf8())
	return snapshot if snapshot is Dictionary else ERR_FILE_CORRUPT


static func _write(path: String, bytes: PackedByteArray) -> Error:
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		return FileAccess.get_open_error()
	file.store_buffer(bytes)
	file.close()

	# Before 4.4 store_buffer() did not say whether it worked. A full disk leaves a short file.
	file = FileAccess.open(path, FileAccess.READ)
	if file == null:
		return FileAccess.get_open_error()
	return OK if file.get_length() == bytes.size() else ERR_FILE_CANT_WRITE

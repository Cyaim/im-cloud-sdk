class_name ImCursorStore
extends RefCounted
## Where cursors live between runs. Extend it to keep them next to your own messages, or use
## ImFileCursorStore.
##
## Whatever clears your messages must clear the cursors too, cursors first: positions without messages
## show an empty conversation that never refills. A store serves one ImClient at a time, because
## load() and save() move the whole snapshot and two live clients would overwrite each other.
##
## Both methods may be coroutines. The SDK never runs two calls at once.


## A store that holds nothing yet returns this. An empty Dictionary does not mean the same: it is what
## a `-> Dictionary` function returns when a script error stops it, and counts as a failed load.
static func empty_snapshot() -> Dictionary:
	return {"convSeqs": {}, "conversationCursor": 0}


## Called once, before the first connect. Return the last snapshot saved, or empty_snapshot(). If it
## exists but cannot be read, return an Error code instead: taking that for a new install would skip
## every message the user is owed (CONTRACT §5.8).
func load() -> Variant:
	return ERR_UNAVAILABLE


## Return true once the snapshot is stored, false if it is not; the SDK then tries again later. The
## snapshot is plain data that survives JSON.
func save(_snapshot: Dictionary) -> bool:
	return false

class_name ImCursorStore
extends RefCounted
## Where cursors live between runs. Extend it to keep them next to your own messages, or use
## ImFileCursorStore.
##
## Whatever clears your messages must clear the cursors too, cursors first: positions without messages
## show an empty conversation that never refills. A store serves one ImClient at a time, because
## load() and save() move the whole snapshot and two live clients would overwrite each other.
##
## Both methods may be coroutines, as long as they return on the main thread. The SDK never runs two calls
## at once.


## What load() returns when it is certain that nothing was ever stored, and only then. An empty Dictionary
## does not mean the same: it counts as a failed load.
static func empty_snapshot() -> Dictionary:
	return {"convSeqs": {}, "conversationCursor": 0}


## Called once, before the first connect. Return one of three things:
## - the last snapshot saved;
## - empty_snapshot(), when your storage answered that there is none;
## - {} or an Error code for everything else: it could not be read, or it is damaged.
##
## Never take "I read nothing" for "there is nothing". A function stopped by a script error does not stop
## its caller; it returns null, or the empty value of its declared type: "", 0, false, {}. Reporting that as
## empty_snapshot() skips every message the user is owed, without any error (CONTRACT §5.8). So let your
## storage say "not found" with a value that none of those can be mistaken for.
func load() -> Variant:
	return ERR_UNAVAILABLE


## Return true once the snapshot is stored, false if it is not; the SDK then tries again later. The
## snapshot is plain data that survives JSON.
func save(_snapshot: Dictionary) -> bool:
	return false

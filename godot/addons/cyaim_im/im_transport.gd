class_name ImTransport
extends RefCounted
## One connection attempt, polled from the main thread. Subclass it to replace the socket.

enum State { CONNECTING, OPEN, CLOSING, CLOSED }


## Starts connecting. Anything but OK means the attempt could not even begin.
func connect_to(_url: String) -> Error:
	return ERR_UNCONFIGURED


## Moves the connection along. Called once a frame, also after close() until it reads CLOSED.
func poll() -> void:
	pass


func get_ready_state() -> State:
	return State.CLOSED


## Text frames that arrived since the last call, oldest first.
func receive() -> PackedStringArray:
	return PackedStringArray()


func send_text(_text: String) -> Error:
	return ERR_UNCONFIGURED


func close(_code: int, _reason: String) -> void:
	pass


## The reason in the peer's close frame. The only thing that tells a kick from a dead network.
func get_close_reason() -> String:
	return ""

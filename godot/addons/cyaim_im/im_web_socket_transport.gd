class_name ImWebSocketTransport
extends "im_transport.gd"
## The default transport, over Godot's WebSocketPeer.

var _peer := WebSocketPeer.new()


func _init(inbound_buffer_bytes: int, outbound_buffer_bytes: int) -> void:
	_peer.inbound_buffer_size = inbound_buffer_bytes
	_peer.outbound_buffer_size = outbound_buffer_bytes


func connect_to(url: String) -> Error:
	return _peer.connect_to_url(url)


func poll() -> void:
	_peer.poll()


func get_ready_state() -> State:
	match _peer.get_ready_state():
		WebSocketPeer.STATE_CONNECTING:
			return State.CONNECTING
		WebSocketPeer.STATE_OPEN:
			return State.OPEN
		WebSocketPeer.STATE_CLOSING:
			return State.CLOSING
	return State.CLOSED


func receive() -> PackedStringArray:
	var frames := PackedStringArray()
	while _peer.get_available_packet_count() > 0:
		var packet := _peer.get_packet()
		if _peer.was_string_packet():
			frames.append(packet.get_string_from_utf8())
	return frames


func send_text(text: String) -> Error:
	return _peer.send_text(text)


func close(code: int, reason: String) -> void:
	_peer.close(code, reason)


func get_close_reason() -> String:
	return _peer.get_close_reason()

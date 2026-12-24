extends Control
## One chat between two users: connect, load the history, send, receive, and survive a lost connection.

# This project uses the SDK next to it. In yours, copy addons/cyaim_im and leave these lines out: the classes
# are then global.
const ImClient := preload("res://../addons/cyaim_im/im_client.gd")
const ImClientOptions := preload("res://../addons/cyaim_im/im_client_options.gd")
const ImConnection := preload("res://../addons/cyaim_im/im_connection.gd")
const ImConversationId := preload("res://../addons/cyaim_im/im_conversation_id.gd")
const ImFileCursorStore := preload("res://../addons/cyaim_im/im_file_cursor_store.gd")

## Set these on the Example node, or after `--` on the command line: `--user_id=alice --token=...`.
@export var endpoint := "ws://localhost:5180"
@export var app_id := ""
@export var user_id := ""
## A user token. Your backend issues it, with POST /v1/users/{userId}/token; it lives for days, not for ever.
@export var token := ""
## Whom to talk to.
@export var peer_id := ""

var im: ImClient
var chat := ""
## seq -> line. By seq, so a message that arrives twice is shown once and in its place.
var lines := {}


func _ready() -> void:
	for argument in OS.get_cmdline_user_args():
		var pair := argument.trim_prefix("--").split("=", true, 1)
		if pair.size() == 2 and pair[0] in ["endpoint", "app_id", "user_id", "token", "peer_id"]:
			set(pair[0], pair[1])
	if app_id.is_empty() or user_id.is_empty() or token.is_empty() or peer_id.is_empty():
		%Status.text = "Set app_id, user_id, token and peer_id on the Example node."
		return

	chat = ImConversationId.single(user_id, peer_id)
	%Input.text_submitted.connect(_on_text_submitted)

	var options := ImClientOptions.new()
	options.endpoint = endpoint
	options.app_id = app_id
	options.user_id = user_id
	options.token = token
	# Empty on the Web: make one up there and keep it.
	options.device_id = OS.get_unique_id() if OS.get_unique_id() else "example-" + user_id
	options.cursor_store = ImFileCursorStore.for_account(endpoint, app_id, user_id)

	im = ImClient.new(options)
	add_child(im)
	im.state_changed.connect(_on_state_changed)
	im.message_received.connect(_on_message_received)
	im.conversation_needs_reload.connect(func(_conversation_id: String) -> void: _load_history())
	im.kicked.connect(func(reason: String) -> void: %Status.text = "Signed out by the server: " + reason)

	# Waits out a bad network. After this the SDK reconnects by itself and fetches what was missed.
	var connected := await im.connect_to_server()
	if not is_inside_tree():
		return # The window was closed meanwhile. Freeing the client ends every call that is waiting.
	if connected.ok:
		_load_history()
	else:
		%Status.text = str(connected.error)


func _on_state_changed(state: int) -> void:
	%Status.text = "%s: %s" % [user_id, str(ImConnection.State.find_key(state)).to_lower()]
	%Input.editable = state == ImConnection.State.OPEN


func _on_message_received(message: Dictionary) -> void:
	if message.conversationId == chat:
		_show(message)
	# Now it is stored, as far as this example stores anything: do not deliver it again after a restart.
	im.commit(message.conversationId, message.seq)


func _on_text_submitted(text: String) -> void:
	%Input.clear()
	var sent := await im.msg.send({"receiverId": peer_id, "content": {"text": text}})
	if not is_inside_tree():
		return
	if sent.ok:
		# The server does not send your own message back to you.
		_show({"seq": sent.data.seq, "senderId": user_id, "content": {"text": text}})
		im.commit(chat, sent.data.seq)
	else:
		%Status.text = "Not sent: %s" % sent.error
		%Input.text = text


func _load_history() -> void:
	var page := await im.msg.history({"conversationId": chat, "limit": 50})
	if page.ok and is_inside_tree():
		for message: Dictionary in page.data.items:
			_show(message)


func _show(message: Dictionary) -> void:
	var content: Variant = message.get("content")
	var text: String = str(content.get("text", "")) if content is Dictionary else ""
	lines[int(message.seq)] = "%s: %s" % [message.senderId, text if text else "(not a text message)"]

	var seqs := lines.keys()
	seqs.sort()
	%Messages.clear()
	for seq: int in seqs:
		%Messages.add_item(lines[seq])
	%Messages.ensure_current_is_visible()

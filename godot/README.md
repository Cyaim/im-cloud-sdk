# Cyaim IM SDK for Godot

Pure GDScript, no dependencies, Godot 4.3 or later. Everything runs on the main thread, so it works in
Web exports without thread support, and on Android and iOS.

> **Status: no typed methods yet.** Connection, reconnect, token refresh, the request pipeline, server
> events, cursors and gap repair work. Call endpoints with `invoke()`; `im.msg.send(...)` and the like do
> not exist yet.

## Install

Copy `addons/cyaim_im` into your project's `addons` folder. The classes register themselves; enabling the
plugin in Project Settings is optional.

## Use

```gdscript
extends Node

var im: ImClient

func _ready() -> void:
	var options := ImClientOptions.new()
	options.endpoint = "wss://im.example.com"
	options.app_id = "my-app"
	options.user_id = "alice"
	options.token = await fetch_token_from_my_backend()
	options.device_id = my_stable_device_id()
	options.on_token_expired = fetch_token_from_my_backend
	options.cursor_store = ImFileCursorStore.for_account(
			options.endpoint, options.app_id, options.user_id)

	im = ImClient.new(options)
	add_child(im)
	im.message_received.connect(_on_message)
	im.conversation_needs_reload.connect(reload_from_history)
	im.on_event(ImPushTarget.Read, func(payload: Variant) -> void: print(payload))

	var connected := await im.connect_to_server()
	if not connected.ok:
		print(connected.error)
		return

	var sent := await im.invoke("msg.send", {
		"receiverId": "bob",
		"contentType": 1,
		"content": {"text": "hi"},
		"clientMsgId": my_unique_id(),
	})
	if not sent.ok:
		print(sent.error.code, sent.error.trace_id)

func _on_message(message: Dictionary) -> void:
	my_database.insert_or_ignore(message.messageId, message)
	im.commit(message.conversationId, message.seq)
```

The client must be in the scene tree, or have its `poll(delta)` called every frame. It keeps running while
the game is paused.

**Outside the tree it stops completely.** After `remove_child(im)`, or when the scene that holds it is
taken out, nothing is polled: calls in progress neither complete nor time out, so an `await` on one waits
until the client is back in the tree, and no heartbeats are sent meanwhile. Keep the
client in an autoload, or call `im.poll(delta)` yourself.

For the same reason `on_token_expired` should belong to something that outlives the scene. A coroutine of a
freed node never returns; the SDK gives up on it after `request_timeout_ms` and goes on as if there were no
new token.

## Receiving every message once you have been away

The SDK notices when a message is missing and fetches it, both while connected and after a disconnection
or a restart. Your part:

- **Call `commit(conversation_id, seq)` after you have stored a message.** That is the position a restart
  resumes from. Without it, every restart delivers everything again from the first message this device ever
  saw, and beyond 500 messages asks you to reload the conversation instead. Losing the network does not
  deliver anything again.
- **Ignore a `messageId` you already have.** Messages arrive at least once. A message you sent with
  `invoke("msg.send")` may also arrive in `message_received`.
- **On `conversation_needs_reload`, load that conversation again with `msg.history`.** More than
  `max_auto_repair_seq` messages were missed, or the server refused to return them, and they will not be
  delivered one by one.
- **Clear the cursors whenever you clear your messages**, cursors first. An account that keeps its messages
  keeps its cursors.

`cursor_store` is required, and `connect_to_server()` fails with `1001` without it:

| | |
|---|---|
| `ImFileCursorStore.for_account(...)` | a JSON file under `user://`, one per server, application and user |
| `ImFileCursorStore.new(path)` | the same at a path you choose; use one per account |
| `ImMemoryCursorStore.new()` | nothing survives a restart, and what arrives in between is lost |
| your own | extend `ImCursorStore`, for example to use the database your messages are in |

```gdscript
class_name MyCursorStore
extends ImCursorStore

func load() -> Variant:
	var text: Variant = await my_database.read("cursors")
	return JSON.parse_string(text) if text else empty_snapshot()

func save(snapshot: Dictionary) -> bool:
	return await my_database.write("cursors", JSON.stringify(snapshot))
```

- Return `empty_snapshot()` only when nothing was ever stored. Anything that is not a snapshot counts as a
  failed load: it is reported through `error_raised`, and until the next start the SDK delivers live messages
  but fetches nothing that was missed and saves no position. Starting from nothing instead would skip
  messages for good.
- A store belongs to one client at a time. Before another client uses it, await `flush_cursors()`, then call
  `disconnect_from_server()` on the first.
- In a Web export `user://` is copied to IndexedDB after the frame that wrote to it, so a tab closed at that
  moment loses the last write. In private browsing it may not be kept at all.

## Results and errors

GDScript has no exceptions, so every call returns an `ImResult`. Check `ok` first.

| | `ok` | `data` | `error` | `cancelled` |
|---|---|---|---|---|
| success | true | the payload, or null | null | false |
| failure | false | null | `ImError` | false |
| cancelled | false | null | null | true |

Branch on `error.code` (see `ImErrorCode`), never on the message.

- **1004 means the outcome is unknown.** The request may have run. A `msg.send` with the same `clientMsgId`
  is safe to repeat.
- **1005 means it was never sent.** Requests made while offline fail at once and are not queued.
- `error.is_retryable` and `error.requires_reauth` classify the code. The SDK never repeats a business call
  on its own, except once after refreshing an expired token.

## Several calls at once, cancelling, timeouts

`start()` returns immediately with the call in progress:

```gdscript
var conversations := im.start("conv.list", {"limit": 50})
var unread := im.start("conv.unreadTotal")
print((await conversations.wait()).data, (await unread.wait()).data)
```

```gdscript
var options := ImRequestOptions.new()
options.timeout_ms = 5000
options.cancel_token = ImCancelToken.new()
im.invoke("msg.search", {"keyword": "x"}, options)
options.cancel_token.cancel()
```

One token can be passed to several calls and cancels them all. Cancelling abandons the reply. It does not undo what the server has already done.

## Things to know

- `connect_to_server()` waits out failed attempts and keeps retrying. It returns a failure when the session
  is refused (`1100`), the token has expired with no new one (`1101`), or the endpoint is not a WebSocket
  address (`1001`).
- `kicked` means the server ended the session, and the SDK stays closed.
- Message ids are strings. They do not fit in a float, which is what Godot's JSON uses for numbers.
- A frame larger than `inbound_buffer_bytes` (4 MiB) closes the connection.
- The methods are not called `connect` and `disconnect` because every Godot object already has those, for
  signals.

## Tests

```
godot --headless --path godot -s tests/run.gd
```

They use a fake socket and a fake clock. Running them takes Godot 4.5 or later; the addon does not.

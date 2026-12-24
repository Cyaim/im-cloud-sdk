# Cyaim IM SDK for Godot

Pure GDScript, no dependencies, Godot 4.3 or later. Everything runs on the main thread, so it works in
Web exports without thread support, and on Android and iOS.

> **Status: core only.** Connection, reconnect, heartbeat, token refresh, the request pipeline and server
> events work. Cursors and gap repair do not exist yet: messages that arrive while the client is offline
> are not fetched. Typed methods (`im.msg.send(...)`) do not exist yet either; call endpoints with
> `invoke()`.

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

	im = ImClient.new(options)
	add_child(im)
	im.message_received.connect(func(message: Dictionary) -> void: print(message.content))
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
```

The client must be in the scene tree, or have its `poll()` called every frame. It keeps running while the
game is paused.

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

Cancelling abandons the reply. It does not undo what the server has already done.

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

extends "delivery_test_case.gd"
## An open client whose typed methods a test calls and answers.

const ImConversationId := preload("res://addons/cyaim_im/im_conversation_id.gd")
const ImDeskEvents := preload("res://addons/cyaim_im/im_desk_events.gd")
const ImEnums := preload("res://addons/cyaim_im/im_enums.gd")
const ImModels := preload("res://addons/cyaim_im/im_models.gd")
const ImPlatform := preload("res://addons/cyaim_im/im_platform.gd")
const ImResult := preload("res://addons/cyaim_im/im_result.gd")
const ImRoomEvents := preload("res://addons/cyaim_im/im_room_events.gd")
const ImStreamAssembler := preload("res://addons/cyaim_im/im_stream_assembler.gd")
const ImStreamEvents := preload("res://addons/cyaim_im/im_stream_events.gd")
const ImStreamWriter := preload("res://addons/cyaim_im/im_stream_writer.gd")

## A message id that a float cannot hold.
const BIG := "360381357961969667"

## Fields the server overwrites before it reads them, so no SDK offers them.
const OMITTED := {"RecallMessageRequest": ["asAdmin"], "PublishKeysRequest": ["deviceId", "platform"]}


## ImModels name -> the server's, where they differ.
const SERVER_NAMES := {"ImMessage": "Message", "RoomMessage": "SendMessageRequest"}


## A typed call in progress.
class Pending:
	var result: ImResult = null


## An open client with nothing left to catch up on.
func open() -> ImClient:
	start_and_sync(options())
	return client


func begin(method: Callable, args := []) -> Pending:
	var pending := Pending.new()
	_drive(method, args, pending)
	return pending


func _drive(method: Callable, args: Array, pending: Pending) -> void:
	pending.result = await method.callv(args)


## The body of the latest request to `target`. The envelope and the numbers are checked on the way: a
## whole number written as 5.0 is refused by the server.
func body(target: String, index := -1) -> Variant:
	var sent := requests(target)
	if sent.is_empty():
		check(false, "nothing was sent to %s" % target)
		return null
	check_eq(sent[index].keys(), ["id", "target", "body"], "envelope of " + target)
	return sent[index].body


func raw(target: String) -> String:
	for text in socket().raw_sent:
		if text.contains('"target":"%s"' % target):
			return text
	return ""


## Answers the latest request to `target`.
func answer(target: String, data: Variant = null) -> void:
	socket().reply_latest(target, data)
	step()


## The server leaves out what is null, so many replies have no `data` at all.
func answer_without_data(target: String, code := 0, message := "") -> void:
	socket().deliver({"id": socket().requests_to(target).back().id, "target": target, "status": 0,
			"body": {"code": code, "message": message, "serverTime": 1}})
	step()


func refuse(target: String, code: int, message := "", trace_id := "") -> void:
	socket().reply(socket().requests_to(target).back(), null, code,
			{"message": message, "traceId": trace_id})
	step()


## Calls, checks the body, answers, and returns what the method returned.
func round_trip(method: Callable, args: Array, target: String, expected_body: Dictionary,
		data: Variant = null) -> Variant:
	var pending := begin(method, args)
	check_eq(body(target), expected_body, target)
	answer(target, data)
	return settled(pending, target)


func settled(pending: Pending, what := "") -> Variant:
	check(pending.result != null and pending.result.ok, what + " did not succeed")
	return pending.result.data if pending.result != null else null


func check_refused(pending: Pending, code: int, target: String, retryable := false, trace_id := "") -> void:
	var error: ImError = pending.result.error if pending.result != null else null
	check(error != null, "%s was not refused" % target)
	if error != null:
		check_eq([error.code, error.target, error.is_retryable, error.trace_id],
				[code, target, retryable, trace_id], target)


# --------------------------------------------------------------- the inventory

# Not static: see test_scripts.gd.
var _inventory := {}


func inventory() -> Dictionary:
	if _inventory.is_empty():
		_inventory = ImJson.decode(read_sdk_file("endpoint-inventory.json"))
	return _inventory


func declared(type_name: String) -> Array:
	return inventory().payloadTypes[type_name].properties \
			.map(func(property: Dictionary) -> String: return property.name)


## target -> the server's request type, or null.
func request_types(targets: Array) -> Dictionary:
	var types := {}
	for endpoint: Dictionary in inventory().endpoints:
		if endpoint.target in targets:
			types[endpoint.target] = endpoint.requestType
	return types


static func without(fields: Dictionary, keys: Array) -> Dictionary:
	var rest := fields.duplicate(true)
	for key: String in keys:
		rest.erase(key)
	return rest


## `msg.streamBegin` -> the method `im.msg.stream_begin`.
func method_for(target: String) -> Callable:
	var space: Object = client.get(target.get_slice(".", 0))
	var name := target.get_slice(".", 1).to_snake_case()
	return Callable(space, "get_conversation" if target == "conv.get" else name)

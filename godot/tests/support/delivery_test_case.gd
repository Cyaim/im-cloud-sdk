extends "connection_test_case.gd"
## A client on a fake socket, clock and cursor store. The scenarios come from the TypeScript tests; the
## helpers say what the server does.

const ImJson := preload("res://addons/cyaim_im/im_json.gd")

const T := 1767225600000

var client: ImClient
var delivered: Array[Dictionary] = []
var reloads: Array[String] = []
var errors: Array[ImError] = []

var _clients: Array[ImClient] = []


func after_each() -> void:
	for each in _clients:
		each.free()


## Every client a test started, because a re-login has two.
func step(ms := 0) -> void:
	clock.now += ms
	for each in _clients:
		each.poll()


func store() -> FakeCursorStore:
	return client._delivery._options.cursor_store


## Creates a client without connecting it. The records start empty.
func create(with: ImClientOptions) -> ImClient:
	client = ImClient.new(with)
	_clients.append(client)
	delivered = []
	reloads = []
	errors = []
	client.message_received.connect(delivered.append)
	client.conversation_needs_reload.connect(reloads.append)
	client.error_raised.connect(errors.append)
	return client


## Connects, and stops with the first `conn.sync` unanswered.
func start(with: ImClientOptions) -> void:
	create(with)
	client.connect_to_server()
	accept()


## Connects and answers the first `conn.sync`, with nothing to catch up on unless told otherwise.
func start_and_sync(with: ImClientOptions, conversations := {}, more := {}) -> void:
	start(with)
	answer_run(conversations, more)


func with_store(conv_seqs := {}, conversation_cursor := 0) -> ImClientOptions:
	var made := options()
	made.cursor_store = FakeCursorStore.new(conv_seqs, conversation_cursor)
	return made


## Drops the socket and opens the next one, leaving its `conn.sync` unanswered.
func reconnect() -> void:
	var count := sockets.size()
	socket().die()
	step()
	check_eq(sockets.size(), count + 1, "sockets after a reconnect")
	accept()


## A cold start: the client goes away and a new one takes over its store.
func restart() -> void:
	var made := options()
	made.cursor_store = store()
	client.disconnect_from_server()
	start(made)


# ------------------------------------------------------------------ the server

## `conversations` is `id -> maxSeq` or `id -> [maxSeq, updatedAt]`.
func answer_run(conversations := {}, more := {}) -> void:
	var list := []
	for id: String in conversations:
		var entry: Array = conversations[id] if conversations[id] is Array else [conversations[id], T]
		list.append({"conversationId": id, "maxSeq": entry[0], "updatedAt": entry[1]})
	var reply := {"conversations": list, "gapsFrom": {}, "hasMore": false}
	reply.merge(more, true)
	socket().reply_latest("conn.sync", reply)
	step()


func refuse_run(code: int) -> void:
	socket().reply(socket().requests_to("conn.sync").back(), null, code)
	step()


## Requests on the current socket, with whole numbers as int.
func requests(target: String) -> Array:
	return socket().requests_to(target).map(ImJson._whole_numbers_to_int)


func repair_count() -> int:
	return socket().requests_to("msg.sync").size()


func check_repair(index: int, conversation_id: String, from_seq: int, to_seq: int) -> void:
	var repairs := requests("msg.sync")
	check(repairs.size() > index, "repair %d was never asked for" % index)
	if repairs.size() > index:
		var body: Dictionary = repairs[index].body
		check_eq([body.conversationId, body.fromSeq, body.toSeq], [conversation_id, from_seq, to_seq],
				"repair %d" % index)


## Answers repair `index` with from_seq..to_seq, or with nothing when to_seq is lower.
func answer_repair(index: int, from_seq: int, to_seq: int, more := {}) -> void:
	var repairs := socket().requests_to("msg.sync")
	if repairs.size() <= index:
		check(false, "repair %d was never asked for" % index)
		return
	var reply := {"messages": range(from_seq, to_seq + 1).map(
			message.bind(repairs[index].body.conversationId)), "hasMore": false}
	reply.merge(more, true)
	socket().reply(repairs[index], reply)
	step()


func refuse_repair(index: int, code: int) -> void:
	var repairs := socket().requests_to("msg.sync")
	if repairs.size() <= index:
		check(false, "repair %d was never asked for" % index)
		return
	socket().reply(repairs[index], null, code)
	step()


static func message(seq: int, conversation_id: String) -> Dictionary:
	return {
		"conversationId": conversation_id,
		"conversationType": 1,
		"seq": seq,
		"messageId": str(1000 + seq),
		"senderId": "bob",
		"content": {"text": "m%d" % seq},
		"sendTime": 1,
		"createTime": 1,
	}


## Live messages, one frame each.
func live(conversation_id: String, seqs: Array) -> void:
	for seq: int in seqs:
		socket().push("evt.message", message(seq, conversation_id))
	step()


## Sends a message the server stores as `seq`, and does with the reply what the typed send will do.
func send(conversation_id: String, seq: int) -> void:
	var call := client.start("msg.send", {"conversationId": conversation_id, "content": {"text": "hi"}})
	socket().reply_latest("msg.send",
			{"messageId": "9", "seq": seq, "conversationId": conversation_id, "createTime": 1})
	step()
	client._delivery.remember_own_send(call.result.data)


# --------------------------------------------------------------------- results

func seqs(conversation_id := "c1") -> Array:
	return delivered.filter(func(m: Dictionary) -> bool: return m.conversationId == conversation_id) \
			.map(func(m: Dictionary) -> int: return m.seq)


## "c1:4" for every message, across conversations.
func trail() -> Array:
	return delivered.map(func(m: Dictionary) -> String: return "%s:%d" % [m.conversationId, m.seq])


func check_once(expected: Array) -> void:
	for seq: int in expected:
		check_eq(seqs().count(seq), 1, "times seq %d was handed over" % seq)


func conversation_cursor() -> int:
	return client.get_cursor_snapshot().conversationCursor


func reported() -> Dictionary:
	return requests("conn.sync").back().body


## Milliseconds until each repair retry that is waiting.
func retry_delays() -> Array:
	var timers := client._connection.get_timers()
	return client._delivery._retries.values() \
			.filter(func(retry: Object) -> bool: return retry.timer != 0) \
			.map(func(retry: Object) -> int: return timers._entries[retry.timer][0] - clock.now)


func errors_about(text: String) -> Array:
	return errors.filter(func(error: ImError) -> bool: return error.message.contains(text))

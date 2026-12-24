extends "support/api_test_case.gd"
## Ported from typescript/test/coverage.test.ts: the typed surface against endpoint-inventory.json. The
## inventory lists 107 endpoints and TypeScript types them all, so the tests per tier and per family are one
## here, with the tier in the failure. push_targets, models and enums have no TypeScript counterpart: the
## compiler and the server's parity tests do that work there.

const NAMESPACES: Array[String] = ["conn", "msg", "conv", "user", "friend", "group", "media", "push",
		"moderation", "desk", "room", "keys", "diag"]


func test_implements_the_contract_version_of_the_inventory() -> void:
	check_eq(ImSdk.CONTRACT_VERSION, inventory().contractVersion)


func test_types_every_endpoint_that_typescript_types() -> void:
	open()
	var typed := 0
	for tier: String in inventory().tiers:
		for target: String in inventory().tiers[tier].targets:
			var method := method_for(target)
			if not method.is_valid():
				check(false, "%s %s has no method %s" % [tier, target, method.get_method()])
				continue
			var before := socket().sent.size()
			begin(method, [{}] if method.get_argument_count() == 2 else [])
			check_eq(socket().sent.size(), before + 1, "frames sent by " + target)
			check_eq(socket().sent.back().target, target, tier)
			answer(target)
			typed += 1
	check_eq(typed, inventory().totals.implemented.typescript, "endpoints typed")
	check_eq(typed, inventory().endpoints.size(), "endpoints in the inventory")
	check_eq(typed, 107, "the server grew or lost an endpoint")


func test_names_no_endpoint_the_server_does_not_have() -> void:
	open()
	var allowed: Array[String] = ["is_registered", "get_current_token", "set_token", "clear_token",
			"register_on_connect"]
	var targets: Array = inventory().endpoints.map(func(each: Dictionary) -> String: return each.target)
	for space in NAMESPACES:
		var known := targets.filter(func(target: String) -> bool: return target.begins_with(space + ".")) \
				.map(func(target: String) -> StringName: return method_for(target).get_method())
		for method: Dictionary in client.get(space).get_script().get_script_method_list():
			if not (method.name.begins_with("_") or method.name in allowed):
				check(StringName(method.name) in known, "%s.%s is not an endpoint" % [space, method.name])


func test_keeps_the_nine_short_names_and_invoke() -> void:
	create(options())
	for name: String in ["send", "send_text", "history", "recall", "react", "set_typing", "conversations",
			"mark_read", "total_unread", "invoke"]:
		check(client.has_method(name), name)
	check(not client.msg.has_method("send_text"), "msg.sendText is not an endpoint")


func test_every_push_target_has_a_subscription() -> void:
	open()
	var received := {}
	var note := func(payload: Variant, target: String) -> void: received[target] = payload
	client.message_received.connect(note.bind("evt.message"))
	client.kicked.connect(note.bind("conn.kick"))
	for pair: Array in [
		[client.on_message_update, "evt.messageUpdate"], [client.on_conversation_update, "evt.conversationUpdate"],
		[client.on_read, "evt.read"], [client.on_typing, "evt.typing"], [client.on_presence, "evt.presence"],
		[client.on_friend, "evt.friend"], [client.on_group, "evt.group"], [client.on_system, "evt.system"],
		[client.on_stream_event, "evt.stream"], [client.on_desk_event, "evt.desk"],
	]:
		pair[0].call(note.bind(pair[1]))
	var samples := {
		"evt.message": message(0, "r_lobby"),
		"evt.stream": {"streamId": "st_1", "conversationId": "c1", "index": 1, "delta": "x", "done": false},
		"evt.desk": {"event": "desk.agent", "change": "takeover", "connectionId": "cn_2", "memberId": "m_7"},
	}
	var targets: Array = inventory().pushTargets.values()
	check_eq(targets.size(), 12, "the server grew or lost a push target")
	for target: String in targets:
		if target != "conn.kick":
			# A payload that is not an object is nobody's event.
			socket().push(target, null)
			socket().push(target, samples.get(target, {"probe": target}))
	step()
	socket().die("im-kick:UserBanned")
	step()
	for target: String in targets:
		check(received.get(target) != null, "nobody can subscribe to " + target)
	check_eq(received["evt.read"], {"probe": "evt.read"})


func test_a_subscription_ends_on_its_own() -> void:
	open()
	var typing := []
	var stop := client.on_typing(typing.append)
	client.on_typing(typing.append)
	stop.call()
	socket().push("evt.typing", {"conversationId": "c1", "userId": "bob", "typing": true, "serverTime": 1})
	step()
	check_eq(typing, [{"conversationId": "c1", "userId": "bob", "typing": true, "serverTime": 1}])


func test_models_list_exactly_the_fields_the_server_declares() -> void:
	var shapes: Dictionary = (ImModels as GDScript).get_script_constant_map()
	for endpoint: Dictionary in inventory().endpoints:
		if endpoint.requestType != null:
			check(shapes.has(endpoint.requestType), "ImModels lacks " + endpoint.requestType)
	for type_name: String in shapes:
		if not inventory().payloadTypes.has(type_name):
			continue
		var expected := declared(type_name).filter(
				func(field: String) -> bool: return field not in OMITTED.get(type_name, []))
		var listed: Array = shapes[type_name].keys()
		expected.sort()
		listed.sort()
		check_eq(listed, expected, type_name)


## The two that go by another name here, with what they leave out on purpose.
func test_renamed_models_list_the_fields_of_the_server_type() -> void:
	var left_out := {
		# [JsonIgnore] in the server's code: never on the wire.
		"ImMessage": ["mediaKeys"],
		# A room message has its room for an address, and is not stored, so nothing can quote it.
		"RoomMessage": ["conversationId", "receiverId", "groupId", "conversationType", "quoteMessageId",
				"threadRootId"],
	}
	var shapes: Dictionary = (ImModels as GDScript).get_script_constant_map()
	for type_name: String in SERVER_NAMES:
		var expected := declared(SERVER_NAMES[type_name])
		for field: String in left_out[type_name]:
			check(field in expected, "%s is no field of the server" % field)
			expected.erase(field)
		var listed: Array = shapes[type_name].keys()
		expected.sort()
		listed.sort()
		check_eq(listed, expected, type_name)


func test_enums_hold_the_values_the_server_declares() -> void:
	var enums: Dictionary = (ImEnums as GDScript).get_script_constant_map()
	for name: String in inventory().payloadEnums:
		var expected: Dictionary = inventory().payloadEnums[name]
		match name:
			"Platform":
				check_eq((ImPlatform as GDScript).get_script_constant_map(), expected, name)
			"DeskEndReason":
				# A number in the server's code, a string on the wire, as in TypeScript.
				check_eq(ImEnums.DeskEndReason.BotHandoff, "bot-handoff")
				check_eq((ImEnums.DeskEndReason as GDScript).get_script_constant_map().keys() \
						.map(func(key: StringName) -> String: return key), expected.keys())
			_:
				check_eq(enums.get(name), expected, name)


func test_a_misspelt_field_is_reported() -> void:
	open()
	begin(client.msg.recall, [{"conversation_id": "c1", "messageId": BIG}])
	var warnings: PackedStringArray = engine_log.take_warnings()
	check_eq(warnings.size(), 1)
	check("conversation_id" in warnings[0] and "conversationId" in warnings[0], str(warnings))
	begin(client.group.update, [{"groupId": "team", "update": {"title": "x"}}])
	check(str(engine_log.take_warnings()).contains("title"), "a nested field")
	begin(client.msg.send, [{"receiverId": "bob", "content": {"anything": {"goes": 1}}}])
	check_eq(engine_log.take_warnings(), PackedStringArray())

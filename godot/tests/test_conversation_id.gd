extends "support/api_test_case.gd"
## Ported from typescript/test/single-chat-id.test.ts: every vector of single-chat-id-vectors.json, from
## both ends.


func test_every_shared_vector() -> void:
	var vectors: Dictionary = ImJson.decode(read_sdk_file("single-chat-id-vectors.json"))
	var cases := _cases(vectors)
	check(cases.size() >= 5, "no vectors were read: %s" % str(vectors).left(300))
	for each: Dictionary in cases:
		var id: Variant = each.get("id", each.get("conversationId", each.get("expected")))
		check_eq(ImConversationId.single(each.a, each.b), id, str(each))
		check_eq(ImConversationId.single(each.b, each.a), id, "reversed " + str(each))


func test_orders_by_utf16_code_unit_and_escapes() -> void:
	check_eq(ImConversationId.single("u_bob", "u_alice"), "s_u~1alice_u~1bob")
	check_eq(ImConversationId.single("~a", "b"), "s_b_~0a")
	# U+1F600 is above U+FF5E, but its first UTF-16 unit, D83D, is below.
	check_eq(ImConversationId.single(String.chr(0xFF5E), String.chr(0x1F600)),
			"s_%s_%s" % [String.chr(0x1F600), String.chr(0xFF5E)])


## The entries that have two ends, wherever the file keeps them.
static func _cases(value: Variant) -> Array:
	if value is Dictionary and value.get("a") is String and value.get("b") is String:
		return [value]
	var found := []
	if value is Dictionary or value is Array:
		for item: Variant in value.values() if value is Dictionary else value:
			found.append_array(_cases(item))
	return found

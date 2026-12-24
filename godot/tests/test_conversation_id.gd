extends "support/api_test_case.gd"
## Ported from typescript/test/single-chat-id.test.ts, 4 tests over single-chat-id-vectors.json, and one on
## the order of characters outside the basic plane.

var vectors: Dictionary = ImJson.decode(read_sdk_file("single-chat-id-vectors.json"))


func test_builds_every_vector_whichever_end_comes_first() -> void:
	for each: Dictionary in vectors.build:
		check_eq(ImConversationId.single(each.a, each.b), each.id, str(each))
		check_eq(ImConversationId.single(each.b, each.a), each.id, "ends swapped " + str(each))


func test_rebuilds_every_id_that_parses() -> void:
	for each: Dictionary in vectors.parse:
		if each.ok:
			check_eq(ImConversationId.single(each.a, each.b), each.id)


func test_never_builds_a_refused_id() -> void:
	var refused: Array = vectors.parse.filter(func(each: Dictionary) -> bool: return not each.ok) \
			.map(func(each: Dictionary) -> String: return each.id)
	for each: Dictionary in vectors.build:
		check(ImConversationId.single(each.a, each.b) not in refused, str(each))


func test_the_hardest_vectors_are_still_there() -> void:
	var built: Array = vectors.build.map(func(each: Dictionary) -> String: return each.id)
	for id: String in ["s_alice_bob", "s_u~1alice_u~1bob", "s_a~01_c", "s_user~11_user~110",
			"s_%s_%s" % [String.chr(0x1F600), String.chr(0xFF21)]]:
		check(id in built, id + " is missing from the file")


func test_orders_by_utf16_code_unit() -> void:
	# U+1F600 is above U+FF5E, but its first UTF-16 unit, D83D, is below.
	check_eq(ImConversationId.single(String.chr(0xFF5E), String.chr(0x1F600)),
			"s_%s_%s" % [String.chr(0x1F600), String.chr(0xFF5E)])

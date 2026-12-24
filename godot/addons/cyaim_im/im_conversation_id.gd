class_name ImConversationId
extends RefCounted
## Conversation ids that can be worked out without asking the server.


## The single chat between two users, in either order, before anything was said in it. The rule is
## shared by the server and every SDK; single-chat-id-vectors.json holds it.
static func single(a: String, b: String) -> String:
	return "s_%s_%s" % ([_escape(b), _escape(a)] if _sorts_before(b, a) else [_escape(a), _escape(b)])


static func _escape(user_id: String) -> String:
	return user_id.replace("~", "~0").replace("_", "~1")


## By UTF-16 code unit. Godot compares strings by code point, which orders emoji differently.
static func _sorts_before(a: String, b: String) -> bool:
	var left := a.to_utf16_buffer()
	var right := b.to_utf16_buffer()
	for i in range(0, mini(left.size(), right.size()), 2):
		var x := left.decode_u16(i)
		var y := right.decode_u16(i)
		if x != y:
			return x < y
	return left.size() < right.size()

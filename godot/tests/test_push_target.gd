extends "support/test_case.gd"
## Ported from typescript/test/push-target.test.ts. Its second test is about a TypeScript union type and
## has no equivalent; what it protects, the desk target, is in the list below.

const ImPushTarget := preload("res://addons/cyaim_im/im_push_target.gd")


func test_lists_exactly_the_targets_the_server_can_push() -> void:
	var targets: Array = (ImPushTarget as GDScript).get_script_constant_map().values()
	targets.sort()
	check_eq(targets, [
		"conn.kick", "evt.conversationUpdate", "evt.desk", "evt.friend", "evt.group", "evt.message",
		"evt.messageUpdate", "evt.presence", "evt.read", "evt.stream", "evt.system", "evt.typing",
	])

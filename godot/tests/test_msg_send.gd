extends "support/api_test_case.gd"
## Which sends record the seq they were given. Only msg.send does: the server pushes the messages of
## msg.forward and msg.streamComplete back to this connection, and a room message has no seq. K11 and P2 in
## test_delivery_rules.gd and test_repair_outcomes.gd run through client.msg.send too.


func reply(seq: Variant) -> Dictionary:
	return {"messageId": BIG, "seq": seq, "conversationId": "c1", "clientMsgId": "m", "createTime": 1}


func test_a_reply_that_skips_repairs_the_hole_before_moving_on() -> void:
	open()
	live("c1", [1])
	var pending := begin(client.msg.send, [{"conversationId": "c1", "content": {"text": "hi"}}])
	answer("msg.send", reply("4"))
	check_eq(settled(pending).seq, 4)
	check_repair(0, "c1", 2, 3)
	check_eq(client.get_delivered_seq("c1"), 1, "not before the hole is filled")
	answer_repair(0, 2, 3)
	check_eq(client.get_delivered_seq("c1"), 4)
	check_eq(seqs(), [1, 2, 3], "the message sent is not handed back")
	live("c1", [5])
	check_eq(repair_count(), 1)


func test_a_forward_records_nothing() -> void:
	open()
	live("c1", [1])
	begin(client.msg.forward, [{"sourceConversationId": "c2", "messageIds": [BIG],
			"targetConversationIds": ["c1"]}])
	answer("msg.forward", [reply(2)])
	check_eq(client.get_delivered_seq("c1"), 1)
	live("c1", [2])
	check_eq(seqs(), [1, 2], "it arrives like any other message")


func test_a_refused_send_records_nothing() -> void:
	open()
	live("c1", [1])
	var pending := begin(client.msg.send, [{"conversationId": "c1", "content": {}}])
	refuse("msg.send", 1401)
	check_refused(pending, 1401, "msg.send")
	check_eq(client.get_delivered_seq("c1"), 1)


## From typescript/test/gap-repair.test.ts, left out of test_gap_repair.gd until there was a typed send.
func test_generates_a_different_client_msg_id_each_time_and_keeps_a_given_one() -> void:
	open()
	seed(1)
	begin(client.send, [{"receiverId": "bob", "content": {}}])
	seed(1)
	begin(client.send_text, [{"receiverId": "bob"}, "hi"])
	begin(client.send, [{"receiverId": "bob", "content": {}, "clientMsgId": "mine"}])
	check(body("msg.send", 0).clientMsgId != body("msg.send", 1).clientMsgId, "the id was repeated")
	check_eq(body("msg.send", 2).clientMsgId, "mine")


func test_without_options_or_client_the_methods_fail_instead_of_crashing() -> void:
	var loose := ImClient.new()
	var msg := loose.msg
	check_eq((await msg.recall({"conversationId": "c1", "messageId": "1"})).error.code, 1001)
	loose.free()
	check_eq((await msg.recall({"conversationId": "c1", "messageId": "1"})).error.code, 1001)

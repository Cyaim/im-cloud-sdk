extends "support/api_test_case.gd"
## Ported from typescript/test/wire-kinds.test.ts, whose table of calls is ROWS. What each call must put on
## the wire is not repeated here: it is wire-samples/typescript.json, recorded from the TypeScript SDK and
## judged by the server's own binder.
##
## The TypeScript file has one test per row; here they are the rows of one test, named in its failures. It
## also records that file, which only TypeScript does.

const WireJudge := preload("support/wire_judge.gd")

const C := "c_wire"

## [name of the sample, method, arguments]
const ROWS := [
	["conn.heartbeat", "conn.heartbeat", []],
	["conn.reauth", "conn.reauth", [{"token": "token-2"}]],
	["conn.sync", "conn.sync", [{"convSeqs": {"c_wire": 42}, "conversationCursor": 1758412790000,
			"cursor": "sync:2", "limit": 100}]],
	["msg.send by conversationId, every field", "msg.send", [{"conversationId": C,
			"conversationType": ImEnums.ConversationType.Group, "clientMsgId": "cm-1",
			"contentType": ImEnums.MessageContentType.Image, "content": {"objectKey": "demo/alice/a.png",
			"width": 640}, "mentionAll": true, "mentionedUserIds": ["bob", "carol"], "quoteMessageId": BIG,
			"threadRootId": BIG, "options": {"persistent": false, "updateConversation": false,
			"countUnread": false, "offlinePush": false, "pushConfig": {"title": "Alice", "body": "sent a photo",
			"sound": "ding.caf", "payload": {"deepLink": "app://c_wire"}, "badgeCount": false,
			"channelId": "im_messages"}, "needReceipt": true, "priority": ImEnums.MessagePriority.High,
			"onlineOnly": true, "noSelfSync": true, "expireIn": 5000, "moderationBypass": true},
			"sendTime": 1758412790000, "extensions": {"source": "wire"}}]],
	["msg.send by receiverId, defaults filled in", "msg.send", [{"receiverId": "bob",
			"content": {"text": "hi"}}]],
	["msg.send by groupId", "msg.send", [{"groupId": "team",
			"contentType": ImEnums.MessageContentType.Text, "clientMsgId": "cm-3",
			"content": {"text": "hi all"}, "sendTime": 1758412790001}]],
	["msg.sync", "msg.sync", [{"conversationId": C, "fromSeq": 5, "toSeq": 9, "limit": 5,
			"ascending": false}]],
	["msg.history", "msg.history", [{"conversationId": C, "beforeSeq": 40, "limit": 20}]],
	["msg.recall", "msg.recall", [{"conversationId": C, "messageId": BIG, "reason": "wrong chat"}]],
	["msg.delete", "msg.delete", [{"conversationId": C, "messageIds": [BIG, "7"], "forEveryone": true}]],
	["msg.typing", "msg.typing", [{"conversationId": C, "typing": false}]],
	["conv.list", "conv.list", [{"updatedAfter": 1758412790000, "cursor": "conv:2", "limit": 50}]],
	["conv.get", "conv.get_conversation", [{"conversationId": C}]],
	["conv.read", "conv.read", [{"conversationId": C, "readSeq": 42}]],
	["conv.unreadTotal", "conv.unread_total", []],
	["user.me", "user.me", []],
	["user.profile", "user.profile", [{"userId": "bob"}]],
	["user.batchProfile", "user.batch_profile", [{"userIds": ["bob", "carol"]}]],
	["user.updateProfile", "user.update_profile", [{"patch": {"nickname": "Al", "gender": 1}}]],
	["media.uploadTicket", "media.upload_ticket", [{"fileName": "a.png", "contentType": "image/png",
			"size": 1024}]],
	["media.downloadUrl", "media.download_url", [{"objectKey": "demo/alice/a.png", "lifetimeSeconds": 600}]],
	["push.register", "push.register", [{"provider": "fcm", "token": "fcm-token", "language": "zh-CN"}]],
	["push.unregister", "push.unregister", []],
	["msg.edit", "msg.edit", [{"conversationId": C, "messageId": BIG, "content": {"text": "edited"}}]],
	["msg.forward", "msg.forward", [{"sourceConversationId": C, "messageIds": [BIG, "7"],
			"targetConversationIds": ["g_a", "s_b"], "merge": true, "mergeTitle": "Chat history",
			"clientMsgId": "fw-1"}]],
	["msg.react", "msg.react", [{"conversationId": C, "messageId": BIG, "emoji": "👍", "add": false}]],
	["msg.receipt", "msg.receipt", [{"conversationId": C, "messageIds": [BIG, "7"]}]],
	["conv.setting", "conv.setting", [{"conversationId": C, "setting": {"pinned": true,
			"muted": ImEnums.MuteMode.Silent, "draft": "half a thought", "tags": ["work"],
			"extensions": {"color": "red"}}}]],
	["conv.delete", "conv.delete", [{"conversationId": C}]],
	["conv.clear", "conv.clear", [{"conversationId": C}]],
	["user.presence", "user.presence", [{"userIds": ["bob"]}]],
	["user.subscribePresence", "user.subscribe_presence", [{"userIds": ["bob"], "ttlSeconds": 300}]],
	["user.unsubscribePresence", "user.unsubscribe_presence", [{"userIds": ["bob"]}]],
	["friend.list", "friend.list", [{"cursor": "f:2", "limit": 100}]],
	["friend.add", "friend.add", [{"userId": "bob", "greeting": "hi", "source": "search"}]],
	["friend.handleRequest", "friend.handle_request", [{"fromUserId": "bob", "accept": true,
			"reason": "welcome"}]],
	["friend.requestList", "friend.request_list", [{"incoming": false, "cursor": "fr:2", "limit": 100}]],
	["friend.delete", "friend.delete", [{"userId": "bob"}]],
	["friend.blockList", "friend.block_list", [{"cursor": "b:2", "limit": 100}]],
	["friend.block", "friend.block", [{"userId": "mallory", "reason": "spam"}]],
	["friend.unblock", "friend.unblock", [{"userId": "mallory"}]],
	["group.create", "group.create", [{"groupId": "team", "name": "Team",
			"avatar": "https://cdn.test/a.png", "introduction": "where the team talks",
			"type": ImEnums.GroupType.Super, "memberIds": ["bob", "carol"],
			"joinMode": ImEnums.GroupJoinMode.NeedApproval, "inviteMode": ImEnums.GroupInviteMode.AdminsOnly,
			"maxMemberCount": 500, "extensions": {"dept": "ops"}}]],
	["group.info", "group.info", [{"groupId": "team"}]],
	["group.update", "group.update", [{"groupId": "team", "update": {"name": "Team 2",
			"avatar": "https://cdn.test/b.png", "introduction": "renamed",
			"joinMode": ImEnums.GroupJoinMode.Forbidden, "inviteMode": ImEnums.GroupInviteMode.Forbidden,
			"maxMemberCount": 200, "extensions": {"dept": "eng"}}}]],
	["group.dismiss", "group.dismiss", [{"groupId": "team"}]],
	["group.memberList", "group.member_list", [{"groupId": "team", "cursor": "m:2", "limit": 100}]],
	["group.joined", "group.joined", [{"cursor": "j:2", "limit": 100}]],
	["group.invite", "group.invite", [{"groupId": "team", "userIds": ["dave"], "reason": "new hire"}]],
	["group.kick", "group.kick", [{"groupId": "team", "userIds": ["eve"], "reason": "left the company"}]],
	["group.quit", "group.quit", [{"groupId": "team"}]],
	["group.join", "group.join", [{"groupId": "team", "reason": "colleague"}]],
	["push.clicked", "push.clicked", [{"pushId": "pu_1", "messageId": BIG}]],
	["diag.logRequests", "diag.log_requests", []],
	["diag.logUploaded", "diag.log_uploaded", [{"requestId": "dl_1", "uploaded": true, "sizeBytes": 2048,
			"coveredFromMs": 1758412700000, "volatile": true, "detail": "trimmed to the newest 2 KiB"}]],
	["moderation.report", "moderation.report", [{"targetUserId": "mallory", "conversationId": C,
			"messageId": BIG, "category": "spam", "note": "n"}]],
	["msg.pin", "msg.pin", [{"conversationId": C, "messageId": BIG}]],
	["msg.unpin", "msg.unpin", [{"conversationId": C, "messageId": BIG}]],
	["msg.pins", "msg.pins", [{"conversationId": C}]],
	["msg.favourite", "msg.favourite", [{"conversationId": C, "messageId": BIG}]],
	["msg.unfavourite", "msg.unfavourite", [{"conversationId": C, "messageId": BIG}]],
	["msg.favourites", "msg.favourites", [{"cursor": "fav:2", "limit": 50}]],
	["msg.burn", "msg.burn", [{"conversationId": C, "messageId": BIG}]],
	["msg.search", "msg.search", [{"keyword": "invoice", "conversationId": C,
			"contentTypes": [ImEnums.MessageContentType.Text, ImEnums.MessageContentType.File],
			"senderId": "bob", "startTime": 1756684800000, "endTime": 1759276800000, "cursor": "search:2",
			"limit": 20}]],
	["msg.receiptDetail", "msg.receipt_detail", [{"conversationId": C, "messageId": BIG}]],
	["conv.markUnread", "conv.mark_unread", [{"conversationId": C, "unread": false}]],
	["user.setStatus", "user.set_status", [{"status": "in a meeting"}]],
	["friend.setRemark", "friend.set_remark", [{"userId": "bob", "remark": "Bob (finance)",
			"tags": ["work"]}]],
	["group.transfer", "group.transfer", [{"groupId": "team", "newOwnerId": "bob"}]],
	["group.applicationList", "group.application_list", [{"groupId": "team", "cursor": "app:2",
			"limit": 100}]],
	["group.handleApplication", "group.handle_application", [{"groupId": "team", "applicantId": "u9",
			"accept": true, "reason": "welcome"}]],
	["group.setRole", "group.set_role", [{"groupId": "team", "userId": "bob",
			"role": ImEnums.GroupRole.Admin}]],
	["group.mute", "group.mute", [{"groupId": "team", "mute": false, "untilMs": 1758499200000}]],
	["group.muteMember", "group.mute_member", [{"groupId": "team", "userId": "bob",
			"untilMs": 1758499200000}]],
	["group.setNickname", "group.set_nickname", [{"groupId": "team", "userId": "bob", "nickname": "Bobby"}]],
	["group.announcement", "group.announcement", [{"groupId": "team", "announcement": "Standup at 10:00"}]],
	["desk.request, every field", "desk.request", [{"skill": "billing", "priority": 2,
			"context": {"desk.channel": "app"}}]],
	["desk.request, nothing filled in", "desk.request", []],
	["desk.accept, a named session", "desk.accept", [{"sessionId": "ds_1"}]],
	["desk.accept, the next one waiting", "desk.accept", []],
	["desk.transfer to an agent", "desk.transfer", [{"sessionId": "ds_1", "toAgentId": "a_7",
			"note": "wire"}]],
	["desk.transfer to a skill", "desk.transfer", [{"sessionId": "ds_1", "toSkill": "billing"}]],
	["desk.transfer back to the queue", "desk.transfer", [{"sessionId": "ds_1", "toQueue": true}]],
	["desk.close", "desk.close", [{"sessionId": "ds_1", "resolution": "refunded",
			"tags": ["billing/refund"], "disposition": ImEnums.DeskDisposition.ToLead, "summary": "wire",
			"inviteRating": false}]],
	["desk.status", "desk.status", [{"status": ImEnums.AgentStatus.Busy, "maxConcurrent": 4}]],
	["desk.queue", "desk.queue", []],
	["desk.rate", "desk.rate", [{"sessionId": "ds_1", "score": 2, "resolved": false, "starTags": ["slow"],
			"comment": "wire"}]],
	["desk.suggest", "desk.suggest", [{"sessionId": "ds_1"}]],
	["desk.canned, every filter", "desk.canned", [{"skill": "billing",
			"scope": ImEnums.DeskCannedReplyScope.Personal, "ownerMemberId": "m_1"}]],
	["desk.canned, no filter", "desk.canned", []],
	["room.join", "room.join", [{"roomId": "lobby"}]],
	["room.quit", "room.quit", [{"roomId": "lobby"}]],
	["room.send, every field", "room.send", [{"roomId": "lobby", "message": {"clientMsgId": "room-wire",
			"contentType": ImEnums.MessageContentType.Custom, "content": {"gift": "rocket", "count": 3},
			"mentionAll": true, "mentionedUserIds": ["alice"],
			"options": {"priority": ImEnums.MessagePriority.Low}, "sendTime": 1758412790000,
			"extensions": {"combo": 7}}}]],
	["room.send, defaults filled in", "room.send", [{"roomId": "lobby",
			"message": {"content": {"text": "hi"}}}]],
	["room.onlineCount", "room.online_count", [{"roomId": "lobby"}]],
	["room.memberList, every field", "room.member_list", [{"roomId": "lobby", "cursor": "members:2",
			"limit": 20}]],
	["room.memberList, first page", "room.member_list", [{"roomId": "lobby"}]],
	["room.mute, one member until a time", "room.mute", [{"roomId": "lobby", "userId": "bob",
			"untilMs": 1758499200000}]],
	["room.mute, whole room, unmute", "room.mute", [{"roomId": "lobby"}]],
	["room.kick", "room.kick", [{"roomId": "lobby", "userId": "bob"}]],
	["msg.streamBegin, every field", "msg.stream_begin", [{"conversationId": C, "receiverId": "bob",
			"groupId": "team", "clientMsgId": "stream-1", "contentType": ImEnums.MessageContentType.Text,
			"placeholder": {"name": "Assistant", "avatar": "bots/assistant.png"},
			"options": {"persistent": false, "updateConversation": false, "countUnread": false,
			"offlinePush": false, "pushConfig": {"title": "Assistant", "body": "is replying",
			"sound": "ding.caf", "payload": {"deepLink": "app://c_wire"}, "badgeCount": false,
			"channelId": "im_messages"}, "needReceipt": true, "priority": ImEnums.MessagePriority.High,
			"onlineOnly": true, "noSelfSync": true, "expireIn": 5000, "moderationBypass": true},
			"extensions": {"model": "house-7b"}}]],
	["msg.streamBegin, minimal", "msg.stream_begin", [{"receiverId": "bob", "clientMsgId": "stream-2"}]],
	["msg.streamAppend", "msg.stream_append", [{"streamId": "st_1", "delta": "Hel"}]],
	["msg.streamComplete, every field", "msg.stream_complete", [{"streamId": "st_1",
			"content": {"text": "Hello."}, "extensions": {"tokens": 3}}]],
	["msg.streamComplete, the appended text", "msg.stream_complete", [{"streamId": "st_1"}]],
	["msg.streamAbort, with a reason", "msg.stream_abort", [{"streamId": "st_1",
			"reason": "the model timed out"}]],
	["msg.streamAbort, no reason", "msg.stream_abort", [{"streamId": "st_1"}]],
	["msg.schedule, every field", "msg.schedule", [{"sendAt": 1758416390000, "conversationId": C,
			"receiverId": "bob", "groupId": "team", "conversationType": ImEnums.ConversationType.Group,
			"clientMsgId": "sched-1", "contentType": ImEnums.MessageContentType.Image,
			"content": {"objectKey": "demo/alice/a.png", "width": 640}, "mentionAll": true,
			"mentionedUserIds": ["bob", "carol"], "quoteMessageId": BIG, "threadRootId": BIG,
			"extensions": {"campaign": "birthday"}}]],
	["msg.schedule, minimal", "msg.schedule", [{"sendAt": 1758416390000, "receiverId": "bob",
			"content": {"text": "later"}}]],
	["msg.scheduled, every field", "msg.scheduled", [{"cursor": "sch:2", "limit": 50}]],
	["msg.scheduled, minimal", "msg.scheduled", [{}]],
	["msg.cancelScheduled", "msg.cancel_scheduled", [{"scheduleId": "sch_1"}]],
	["conv.folders", "conv.folders", []],
	["conv.upsertFolder, every field", "conv.upsert_folder", [{"folderId": "f_work", "name": "Work",
			"order": 2, "tags": ["work", "clients"], "unreadOnly": true,
			"types": [ImEnums.ConversationType.Single, ImEnums.ConversationType.Group]}]],
	["conv.upsertFolder, minimal", "conv.upsert_folder", [{"name": "Work"}]],
	["conv.deleteFolder", "conv.delete_folder", [{"folderId": "f_work"}]],
	["msg.translate, every field", "msg.translate", [{"conversationId": C, "messageIds": [BIG, "7"],
			"targetLanguage": "zh-CN", "sourceLanguage": "en"}]],
	["msg.translate, minimal", "msg.translate", [{"conversationId": C, "messageIds": [BIG, "7"],
			"targetLanguage": "ja"}]],
	["keys.publish, every field", "keys.publish",
			[{"identityKey": "BQ+/ra7fXd3Mu8zN3u/wESIzRFVmd4iZqrvM3e7/ABEi", "signedPreKey": {"keyId": "spk-7",
			"publicKey": "q83vASNFZ4mrze8BI0VniavN7wEjRWeJq83vASNFZ4k=",
			"signature": "c2lnbmF0dXJlLW92ZXItdGhlLWRlY29kZWQtc3BrLWJ5dGVzLW5vdC10aGUta2V5SWQ+/w==",
			"createdAt": 1758412790000}, "oneTimePreKeys": [ {"keyId": "otk-1",
			"publicKey": "b3RrLW9uZS1wdWJsaWMta2V5LWJ5dGVzLTMyLWxvbmc+/w=="}, {"keyId": "otk-2",
			"publicKey": "b3RrLXR3by1wdWJsaWMta2V5LWJ5dGVzLTMyLWxvbmc+/w=="}],
			"algorithm": "x3dh-ed25519-aes256gcm-v1"}]],
	["keys.publish, minimal", "keys.publish",
			[{"identityKey": "BQ+/ra7fXd3Mu8zN3u/wESIzRFVmd4iZqrvM3e7/ABEi", "signedPreKey": {"keyId": "spk-7",
			"publicKey": "q83vASNFZ4mrze8BI0VniavN7wEjRWeJq83vASNFZ4k=",
			"signature": "c2lnbmF0dXJlLW92ZXItdGhlLWRlY29kZWQtc3BrLWJ5dGVzLW5vdC10aGUta2V5SWQ+/w=="}}]],
	["keys.upload", "keys.upload", [{"keys": [ {"keyId": "otk-3",
			"publicKey": "b3RrLW9uZS1wdWJsaWMta2V5LWJ5dGVzLTMyLWxvbmc+/w=="}, {"keyId": "otk-4",
			"publicKey": "b3RrLXR3by1wdWJsaWMta2V5LWJ5dGVzLTMyLWxvbmc+/w=="}]}]],
	["keys.remaining, every field", "keys.remaining", [{"deviceId": "device-2"}]],
	["keys.remaining, minimal", "keys.remaining", [{}]],
	["keys.claim", "keys.claim", [{"userId": "bob", "deviceId": "bob-phone"}]],
	["keys.devices, every field", "keys.devices", [{"userId": "bob"}]],
	["keys.devices, minimal", "keys.devices", [{}]],
	["keys.revoke", "keys.revoke", [{"deviceId": "old-laptop"}]],
	["keys.safetyNumber", "keys.safety_number", [{"peerUserId": "bob"}]],
	["im.sendText", "send_text", [{"receiverId": "bob"}, "hi"]],
	["im.history", "history", [C, 40, 20]],
	["im.recall", "recall", [C, BIG, "wrong chat"]],
	["im.react", "react", [C, BIG, "👍", false]],
	["im.setTyping", "set_typing", [C, false]],
	["im.conversations", "conversations", [1758412790000, "conv:2", 50]],
	["im.markRead", "mark_read", [C, 42]],
	["push.setToken", "push.set_token", ["apns", "apns-token"]],
	["StreamWriter.append", "writer.append", ["lo"]],
	["StreamWriter.complete", "writer.complete", [{"extensions": {"tokens": 3}}]],
	["StreamWriter.abort", "writer.abort", []],
]

## Fields that carry a message id, and the endpoints that must be seen sending one.
const ID_KEYS := ["messageId", "messageIds", "quoteMessageId", "threadRootId"]
const ID_TARGETS := ["msg.send", "msg.recall", "msg.delete", "msg.edit", "msg.forward", "msg.react", "msg.receipt",
		"msg.pin", "msg.unpin", "msg.favourite", "msg.unfavourite", "msg.burn", "msg.receiptDetail", "push.clicked",
		"moderation.report", "msg.schedule", "msg.translate"]

## Filled in by the SDK, so only their type can be compared.
const GENERATED: Array[String] = ["clientMsgId", "sendTime"]


func test_every_call_sends_what_the_typescript_sdk_sends() -> void:
	open()
	var judge := WireJudge.new(inventory())
	var types := request_types(inventory().endpoints.map(func(each: Dictionary) -> String: return each.target))
	var carried := {}
	var writer := ImStreamWriter.new(client.msg, {"streamId": "st_1"})
	var samples: Array = ImJson.decode(read_sdk_file("wire-samples/typescript.json")).samples
	var missing := samples.map(func(sample: Dictionary) -> String: return sample.via)

	for row: Array in ROWS:
		var found := samples.filter(func(sample: Dictionary) -> bool: return sample.via == row[0])
		if found.size() != 1:
			check(false, "%d samples are named %s" % [found.size(), row[0]])
			continue
		missing.erase(row[0])
		var sample: Dictionary = found[0]

		var before := socket().sent.size()
		begin(_method_of(row[1], writer), row[2])
		check_eq(socket().sent.size(), before + 1, "frames sent by " + row[0])
		var frame: Dictionary = ImJson._whole_numbers_to_int(socket().sent.back())
		check_eq(frame.target, sample.target, row[0])
		if types.get(sample.target) != null:
			check_eq(judge.judge(types[sample.target], frame.body, row[0]), PackedStringArray(), row[0])
		_check_ids(frame.body, socket().raw_sent[-1], row[0], sample.target, carried)
		if row[0] in ["msg.send by receiverId, defaults filled in", "im.sendText",
				"room.send, defaults filled in"]:
			_pin_generated(frame.body.get("message", frame.body))
		check_eq(frame.body, sample.body, row[0])
		check(not RegEx.create_from_string("[0-9]\\.0*[,}\\]]").search(socket().raw_sent[-1]),
				row[0] + " writes a whole number with a decimal point")
		answer(sample.target)

	check_eq(missing, [], "samples without a row")
	for target: String in ID_TARGETS:
		check(carried.has(target), target + " was never seen sending a message id")
	_check_every_field_was_sent(judge)
	check_eq(engine_log.take_warnings(), PackedStringArray(), "a request field that ImModels does not list")


func test_every_endpoint_has_a_row_and_every_row_its_own_name() -> void:
	var names := ROWS.map(func(row: Array) -> String: return row[0])
	var samples: Array = ImJson.decode(read_sdk_file("wire-samples/typescript.json")).samples
	var sampled := samples.filter(func(sample: Dictionary) -> bool: return sample.via in names) \
			.map(func(sample: Dictionary) -> String: return sample.target)
	for endpoint: Dictionary in inventory().endpoints:
		check(endpoint.target in sampled, "no row for " + endpoint.target)
	for name: String in names:
		check_eq(names.count(name), 1, name)


func test_message_ids_are_quoted_with_every_digit() -> void:
	open()
	begin(client.msg.delete, [{"conversationId": C, "messageIds": [BIG, "7"]}])
	check(raw("msg.delete").contains('"messageIds":["%s","7"]' % BIG), raw("msg.delete"))
	begin(client.msg.recall, [{"conversationId": C, "messageId": BIG}])
	check(raw("msg.recall").contains('"messageId":"%s"' % BIG), raw("msg.recall"))
	begin(client.msg.send, [{"receiverId": "bob", "content": {}, "quoteMessageId": BIG, "threadRootId": BIG}])
	check(raw("msg.send").contains('"quoteMessageId":"%s"' % BIG), raw("msg.send"))
	check(raw("msg.send").contains('"threadRootId":"%s"' % BIG), raw("msg.send"))


func test_send_fills_in_a_string_an_enum_and_a_time() -> void:
	open()
	begin(client.msg.send, [{"receiverId": "bob", "content": {"text": "hi"}}])
	var sent: Dictionary = body("msg.send")
	check(sent.clientMsgId is String and not sent.clientMsgId.is_empty(), "clientMsgId")
	check_eq(sent.contentType, ImEnums.MessageContentType.Text)
	check(sent.sendTime is int and sent.sendTime > T, "sendTime")


## The shorthand methods build their own body. TypeScript leaves an argument that was not given out.
func test_shorthand_without_its_optional_arguments_leaves_them_out() -> void:
	open()
	begin(client.history, [C])
	check_eq(body("msg.history"), {"conversationId": C, "limit": 20})
	begin(client.recall, [C, BIG])
	check_eq(body("msg.recall"), {"conversationId": C, "messageId": BIG})
	begin(client.conversations)
	check_eq(body("conv.list"), {"updatedAfter": 0, "limit": 50})


## Every method that sends, called with as little as it accepts. No TypeScript sample has a null in it.
func test_nothing_that_was_not_given_is_sent_as_null() -> void:
	open()
	for sample: Dictionary in ImJson.decode(read_sdk_file("wire-samples/typescript.json")).samples:
		check(not _has_null(sample.body), "a null in the sample " + sample.via)
	var writer := ImStreamWriter.new(client.msg, {"streamId": "st_1"})
	var tried := 0
	for row: Array in ROWS:
		var method := _method_of(row[1], writer)
		# In ROWS a method's first arguments are the required ones.
		var needed := 0
		for each: Dictionary in method.get_object().get_script().get_script_method_list():
			if each.name == method.get_method():
				needed = each.args.size() - each.default_args.size()
		var before := socket().sent.size()
		begin(method, row[2].slice(0, needed))
		check_eq(socket().sent.size(), before + 1, "frames sent by " + row[0])
		check(not _has_null(socket().sent.back()), "%s sent %s" % [row[0], socket().raw_sent[-1]])
		answer(socket().sent.back().target)
		tried += 1
	check_eq(tried, ROWS.size())


static func _has_null(value: Variant) -> bool:
	if value is Dictionary:
		return value.values().any(_has_null)
	if value is Array:
		return value.any(_has_null)
	return value == null


## `msg.send`, `writer.append`, or a method of the client itself.
func _method_of(name: String, writer: ImStreamWriter) -> Callable:
	if not name.contains("."):
		return Callable(client, name)
	var space := name.get_slice(".", 0)
	return Callable(writer if space == "writer" else client.get(space), name.get_slice(".", 1))


func test_the_frames_the_client_sends_by_itself_bind_too() -> void:
	create(with_store({"c1": 1}, 1))
	begin(client.push.set_token, ["fcm", "t-1"])
	client.connect_to_server()
	accept()
	answer_run({"c1": 3})
	answer_repair(0, 2, 3)
	for i in 60:
		step(1000)
	var frames := []
	for each in sockets:
		frames.append_array(each.sent)
	var targets := frames.map(func(frame: Dictionary) -> String: return frame.target)
	for target: String in ["conn.sync", "msg.sync", "conn.heartbeat", "push.register", "diag.logRequests"]:
		check(target in targets, "%s was not seen in %s" % [target, targets])
	var types := request_types(targets)
	var judge := WireJudge.new(inventory(), false)
	for frame: Dictionary in frames:
		if types.get(frame.target) != null:
			check_eq(judge.judge(types[frame.target], ImJson._whole_numbers_to_int(frame.body), frame.target),
					PackedStringArray(), frame.target)


func test_the_judge_can_see_the_defects_it_exists_for() -> void:
	var judge := WireJudge.new(inventory())
	for control: Array in [
		["a message id as a number", "RecallMessageRequest", {"conversationId": C, "messageId": 7}],
		["message ids as numbers", "ReceiptRequest", {"conversationId": C, "messageIds": [7]}],
		["a long in quotes", "UploadTicketRequest", {"fileName": "a", "contentType": "image/png", "size": "1024"}],
		["an enum by name", "SetRoleRequest", {"groupId": "team", "userId": "bob", "role": "Admin"}],
		["a bool as a number", "MuteGroupRequest", {"groupId": "team", "mute": 1}],
		["a nested bool in quotes", "UpdateConversationSettingRequest",
				{"conversationId": C, "setting": {"pinned": "true"}}],
		["a misspelt key", "RecallMessageRequest", {"conversationId": C, "mesageId": BIG}],
		["a fraction for an int", "CursorRequest", {"limit": 1.5}],
	]:
		check(not judge.judge(control[1], control[2], "control").is_empty(), "the judge accepted " + control[0])


func _check_ids(sent: Variant, text: String, what: String, target: String, carried: Dictionary) -> void:
	if not sent is Dictionary:
		return
	for key: String in sent:
		if key not in ID_KEYS:
			continue
		carried[target] = true
		check_eq(sent[key], [BIG, "7"] if sent[key] is Array else BIG, "%s %s" % [what, key])
		var quoted := '"%s":["%s","7"]' % [key, BIG] if sent[key] is Array else '"%s":"%s"' % [key, BIG]
		check(quoted in text, "%s must quote %s" % [what, key])


## A field in no body has a kind nobody looked at.
func _check_every_field_was_sent(judge: WireJudge) -> void:
	for type_name: String in judge.seen:
		var unsent := declared(type_name).filter(func(field: String) -> bool:
			return not (judge.seen[type_name].has(field) or field in OMITTED.get(type_name, [])))
		check_eq(unsent, [], "never sent of " + type_name)
	for type_name: String in OMITTED:
		for field: String in OMITTED[type_name]:
			check(field in declared(type_name), "the server has no %s.%s" % [type_name, field])
			check(not judge.seen[type_name].has(field), "%s.%s was sent" % [type_name, field])


func _pin_generated(message: Dictionary) -> void:
	check(message.clientMsgId is String and not message.clientMsgId.is_empty(), "clientMsgId")
	check(message.sendTime is int and message.sendTime > T, "sendTime")
	message.clientMsgId = "generated"
	message.sendTime = 1758412790000

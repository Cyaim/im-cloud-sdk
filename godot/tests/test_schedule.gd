extends "support/api_test_case.gd"
## Ported from typescript/test/schedule.test.ts: the seven calls for scheduled messages, folders and
## translation. One test there, one here.

const EVERY_SCHEDULE_FIELD := {
	"sendAt": 1761103600000,
	"conversationId": "c_alice_bob",
	"receiverId": "bob",
	"groupId": "team",
	"conversationType": 2,
	"clientMsgId": "sched-1",
	"contentType": 2,
	"content": {"objectKey": "demo/alice/a.png", "width": 640},
	"mentionAll": true,
	"mentionedUserIds": ["bob", "carol"],
	"quoteMessageId": BIG,
	"threadRootId": BIG,
	"extensions": {"campaign": "birthday"},
}
const EVERY_SCHEDULED_FIELD := {
	"scheduleId": "sch_7f3a",
	"appId": "demo",
	"senderId": "alice",
	"conversationId": "c_alice_bob",
	"sendAt": 1761103600000,
	"createdAt": 1761100000000,
	"messageId": BIG,
	"error": "send failed",
}
const EVERY_FOLDER_FIELD := {
	"folderId": "f_work",
	"name": "Work",
	"order": 2,
	"tags": ["work", "clients"],
	"unreadOnly": true,
	"types": [1, 2],
}
const EVERY_TRANSLATE_FIELD := {
	"conversationId": "c_alice_bob",
	"messageIds": [BIG, "7"],
	"targetLanguage": "zh-CN",
	"sourceLanguage": "en",
}
const EVERY_TRANSLATED_FIELD := {
	"messageId": BIG,
	"text": "你好",
	"cached": true,
	"error": "quota exhausted after this one",
}
const LATER := {"sendAt": 1761103600000, "receiverId": "bob", "content": {"text": "later"}}
const TRANSLATE := {"conversationId": "c_alice_bob", "messageIds": [BIG], "targetLanguage": "zh-CN"}


# ------------------------------------------------------------------ the frames

func test_schedule_carries_every_field_flat() -> void:
	open()
	begin(client.msg.schedule, [EVERY_SCHEDULE_FIELD])
	check_eq(body("msg.schedule"), EVERY_SCHEDULE_FIELD)
	var text := raw("msg.schedule")
	for part: String in ['"sendAt":1761103600000,', '"conversationType":2,', '"contentType":2,',
			'"quoteMessageId":"%s","threadRootId":"%s"' % [BIG, BIG]]:
		check(part in text, "%s is not in %s" % [part, text])


func test_schedule_fills_in_nothing() -> void:
	# Unlike msg.send: the server derives the key from the schedule id.
	open()
	begin(client.msg.schedule, [LATER])
	check_eq(body("msg.schedule"), LATER)


func test_scheduled_sends_an_empty_page_request_by_default() -> void:
	open()
	begin(client.msg.scheduled)
	begin(client.msg.scheduled, [{"cursor": "sch:2", "limit": 50}])
	check_eq(body("msg.scheduled", 0), {})
	check_eq(body("msg.scheduled", 1), {"cursor": "sch:2", "limit": 50})
	check('"limit":50}' in socket().raw_sent[-1], socket().raw_sent[-1])


func test_cancel_scheduled_and_delete_folder_send_their_one_id() -> void:
	open()
	begin(client.msg.cancel_scheduled, [{"scheduleId": "sch_7f3a"}])
	begin(client.conv.delete_folder, [{"folderId": "f_work"}])
	check_eq(body("msg.cancelScheduled"), {"scheduleId": "sch_7f3a"})
	check_eq(body("conv.deleteFolder"), {"folderId": "f_work"})


func test_folders_sends_no_fields() -> void:
	open()
	begin(client.conv.folders)
	check_eq(body("conv.folders"), {})


func test_upsert_folder_carries_all_six_members_and_a_create_only_what_is_given() -> void:
	open()
	begin(client.conv.upsert_folder, [EVERY_FOLDER_FIELD])
	begin(client.conv.upsert_folder, [{"name": "Work"}])
	check_eq(body("conv.upsertFolder", 0), EVERY_FOLDER_FIELD)
	check('"order":2,"tags":["work","clients"],"unreadOnly":true,"types":[1,2]}' in raw("conv.upsertFolder"),
			raw("conv.upsertFolder"))
	check_eq(body("conv.upsertFolder", 1), {"name": "Work"})


func test_translate_carries_every_field_with_quoted_ids() -> void:
	open()
	begin(client.msg.translate, [EVERY_TRANSLATE_FIELD])
	var least := {"conversationId": "c_alice_bob", "messageIds": ["7"], "targetLanguage": "ja"}
	begin(client.msg.translate, [least])
	check_eq(body("msg.translate", 0), EVERY_TRANSLATE_FIELD)
	check('"messageIds":["%s","7"]' % BIG in raw("msg.translate"), raw("msg.translate"))
	check_eq(body("msg.translate", 1), least)


# ----------------------------------------------------------------- the replies

func test_the_samples_set_exactly_the_fields_the_server_declares() -> void:
	for pair: Array in [
		["ScheduleRequest", EVERY_SCHEDULE_FIELD], ["ScheduledMessage", EVERY_SCHEDULED_FIELD],
		["ConversationFolder", EVERY_FOLDER_FIELD], ["UpsertFolderRequest", EVERY_FOLDER_FIELD],
		["TranslateRequest", EVERY_TRANSLATE_FIELD], ["TranslatedMessage", EVERY_TRANSLATED_FIELD],
		["TranslationResult", {"targetLanguage": "", "items": []}], ["ScheduleIdRequest", {"scheduleId": ""}],
		["FolderIdRequest", {"folderId": ""}], ["PageRequest", {"cursor": "", "limit": 0}],
	]:
		check_eq(pair[1].keys(), declared(pair[0]), pair[0])
	check_eq(request_types(["msg.schedule", "msg.scheduled", "msg.cancelScheduled", "conv.folders",
			"conv.upsertFolder", "conv.deleteFolder", "msg.translate"]), {
		"msg.schedule": "ScheduleRequest",
		"msg.scheduled": "PageRequest",
		"msg.cancelScheduled": "ScheduleIdRequest",
		"conv.folders": null,
		"conv.upsertFolder": "UpsertFolderRequest",
		"conv.deleteFolder": "FolderIdRequest",
		"msg.translate": "TranslateRequest",
	})


func test_schedule_returns_the_entry_with_its_numbers_repaired() -> void:
	open()
	var pending := begin(client.msg.schedule, [LATER])
	answer("msg.schedule", EVERY_SCHEDULED_FIELD.merged(
			{"sendAt": "1761103600000", "createdAt": "1761100000000"}, true))
	check_eq(settled(pending), EVERY_SCHEDULED_FIELD)


func test_a_waiting_entry_has_neither_message_id_nor_error() -> void:
	# The state is read from these two, so filling in an empty messageId would turn waiting into sent.
	open()
	var waiting := without(EVERY_SCHEDULED_FIELD, ["messageId", "error"])
	var pending := begin(client.msg.schedule, [LATER])
	answer("msg.schedule", waiting)
	check_eq(settled(pending), waiting)


func test_scheduled_pages_waiting_sent_failed_and_cancelled_entries() -> void:
	open()
	var pending := begin(client.msg.scheduled)
	var base := {"appId": "demo", "senderId": "alice", "conversationId": "c_alice_bob", "createdAt": 1761100000000}
	answer("msg.scheduled", {
		"items": [
			base.merged({"scheduleId": "sch_1", "sendAt": 1761103600000}),
			base.merged({"scheduleId": "sch_2", "sendAt": "1761103700000", "messageId": BIG}),
			base.merged({"scheduleId": "sch_3", "sendAt": 1761103800000, "messageId": 1234}),
			base.merged({"scheduleId": "sch_4", "sendAt": 1761103900000, "error": "send failed"}),
			base.merged({"scheduleId": "sch_5", "sendAt": 1761104000000, "error": "cancelled by sender"}),
		],
		"nextCursor": "sch:6",
		"hasMore": true,
	})
	var page: Dictionary = settled(pending)
	check_eq([page.hasMore, page.nextCursor], [true, "sch:6"])
	check_eq(page.items.map(func(entry: Dictionary) -> Array:
		return [entry.scheduleId, entry.sendAt, entry.get("messageId"), entry.get("error")]), [
			["sch_1", 1761103600000, null, null],
			["sch_2", 1761103700000, BIG, null],
			["sch_3", 1761103800000, "1234", null],
			["sch_4", 1761103900000, null, "send failed"],
			["sch_5", 1761104000000, null, "cancelled by sender"],
		])
	check(not page.items[0].has("messageId"), "a waiting entry has a messageId")


func test_an_empty_outbox_is_an_empty_page() -> void:
	open()
	check_eq(round_trip(client.msg.scheduled, [{"limit": 100}], "msg.scheduled", {"limit": 100},
			{"items": [], "hasMore": false}), {"items": [], "hasMore": false})


func test_folders_is_an_array_and_a_folder_without_types_stays_so() -> void:
	open()
	var every_type := without(EVERY_FOLDER_FIELD, ["types"]).merged(
			{"folderId": "f_all", "name": "All unread", "order": 0}, true)
	check_eq(round_trip(client.conv.folders, [], "conv.folders", {}, [every_type, EVERY_FOLDER_FIELD]),
			[every_type, EVERY_FOLDER_FIELD])
	check_eq(round_trip(client.conv.upsert_folder, [EVERY_FOLDER_FIELD], "conv.upsertFolder", EVERY_FOLDER_FIELD,
			EVERY_FOLDER_FIELD), EVERY_FOLDER_FIELD)
	check_eq(round_trip(client.conv.folders, [], "conv.folders", {}, []), [])


func test_translate_reads_message_ids_as_strings() -> void:
	open()
	var pending := begin(client.msg.translate, [EVERY_TRANSLATE_FIELD])
	answer("msg.translate", {"targetLanguage": "zh-CN", "items": [EVERY_TRANSLATED_FIELD,
			{"messageId": 7, "cached": false, "error": "message was recalled"}]})
	check_eq(settled(pending), {"targetLanguage": "zh-CN", "items": [EVERY_TRANSLATED_FIELD,
			{"messageId": "7", "cached": false, "error": "message was recalled"}]})


func test_cancel_scheduled_and_delete_folder_return_nothing() -> void:
	open()
	var cancel := begin(client.msg.cancel_scheduled, [{"scheduleId": "sch_1"}])
	var remove := begin(client.conv.delete_folder, [{"folderId": "f_work"}])
	answer_without_data("msg.cancelScheduled")
	answer_without_data("conv.deleteFolder")
	check_eq([settled(cancel), settled(remove)], [null, null])


# ---------------------------------------------------------------- the refusals

func check_translation_off(code: int, text: String) -> void:
	open()
	var pending := begin(client.msg.translate, [TRANSLATE])
	refuse("msg.translate", code, text, "trace-1")
	check_refused(pending, code, "msg.translate", false, "trace-1")
	check_eq([pending.result.error.message, pending.result.error.requires_reauth, pending.result.data],
			[text, false, null])
	step(1000)
	check_eq(requests("msg.translate").size(), 1, "times it was sent")
	check_eq(client.get_state(), State.OPEN)
	check_eq(errors.size(), 0, "errors raised for the refusal of one call")


func test_translation_without_a_provider_is_1203() -> void:
	check_translation_off(ImErrorCode.FeatureNotEnabled,
			"no translation provider is configured (IM:Translation:Provider)")


func test_translation_outside_the_plan_is_1204() -> void:
	check_translation_off(ImErrorCode.PlanExpired, "message translation is not included in this plan; "
			+ "start its trial or enable the add-on in the console")


func test_a_refusal_without_data_reads_the_same() -> void:
	open()
	var pending := begin(client.msg.translate, [TRANSLATE])
	answer_without_data("msg.translate", 1203, "message translation is not enabled for this app")
	check_refused(pending, 1203, "msg.translate")
	check_eq(pending.result.error.message, "message translation is not enabled for this app")


func test_scheduling_and_folder_refusals_keep_their_codes() -> void:
	open()
	var calls := [
		[begin(client.msg.schedule, [LATER.merged({"sendAt": 1}, true)]), "msg.schedule", 1001, false],
		[begin(client.msg.cancel_scheduled, [{"scheduleId": "sch_nope"}]), "msg.cancelScheduled", 1002, false],
		[begin(client.msg.scheduled, [{"cursor": "garbage"}]), "msg.scheduled", 1003, true],
		[begin(client.conv.upsert_folder, [{"name": "Work", "tags": ["never-used"]}]), "conv.upsertFolder", 1001,
				false],
		[begin(client.conv.delete_folder, [{"folderId": "f_gone"}]), "conv.deleteFolder", 1002, false],
	]
	for call: Array in calls:
		refuse(call[1], call[2], "refused", "trace-%d" % call[2])
	step(1000)
	for call: Array in calls:
		check_refused(call[0], call[2], call[1], call[3], "trace-%d" % call[2])
		check_eq(requests(call[1]).size(), 1, "times sent: " + call[1])


func test_a_cancel_that_comes_too_late_is_1006() -> void:
	open()
	var pending := begin(client.msg.cancel_scheduled, [{"scheduleId": "sch_1"}])
	refuse("msg.cancelScheduled", 1006, "this message is already being sent and can no longer be cancelled")
	check_refused(pending, ImErrorCode.Conflict, "msg.cancelScheduled")
	check("already being sent" in pending.result.error.message, pending.result.error.message)


func test_scheduling_moves_no_cursor_and_the_message_arrives_like_any_other() -> void:
	open()
	live("c1", [1])
	check_eq(delivered.size(), 1)
	var pending := begin(client.msg.schedule, [
			{"sendAt": 1761103600000, "conversationId": "c1", "content": {"text": "later"}}])
	answer("msg.schedule", without(EVERY_SCHEDULED_FIELD, ["messageId", "error"]).merged(
			{"conversationId": "c1"}, true))
	settled(pending)
	check_eq(client.get_delivered_seq("c1"), 1, "scheduling moved a cursor")
	socket().push("evt.message", message(2, "c1").merged(
			{"messageId": BIG, "clientMsgId": "sch-sch_7f3a", "content": {"text": "later"}}, true))
	step()
	check_eq(delivered.size(), 2)
	check_eq(delivered[-1].messageId, BIG)
	check_eq(client.get_delivered_seq("c1"), 2)
	check_eq(repair_count(), 0)

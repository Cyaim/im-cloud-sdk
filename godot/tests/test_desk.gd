extends "support/api_test_case.gd"
## Ported from typescript/test/desk.test.ts, 21 tests. Two are the TypeScript compiler's work: that
## desk.transfer names exactly one target has become what the three legal forms send, and that a switch over
## the changes is exhaustive has become ImDeskEvents.is_known_change().


static func notice(content: Dictionary) -> Dictionary:
	return {"conversationId": "c1", "seq": 4, "contentType": 9,
			"content": {"sessionId": "ds_1", "customerId": "v_1", "skill": null}.merged(content, true)}


func test_transfer_sends_the_one_target_it_was_given() -> void:
	open()
	for request: Dictionary in [
		{"sessionId": "s1", "toAgentId": "a_7"},
		{"sessionId": "s1", "toSkill": "billing", "note": "refund, needs a supervisor"},
		{"sessionId": "s1", "toQueue": true},
	]:
		begin(client.desk.transfer, [request.duplicate()])
		check_eq(body("desk.transfer"), request)


func test_transfer_reports_the_refusal() -> void:
	open()
	var pending := begin(client.desk.transfer, [{"sessionId": "s1", "toQueue": true, "note": "back to queue"}])
	check_eq(body("desk.transfer"), {"sessionId": "s1", "toQueue": true, "note": "back to queue"})
	refuse("desk.transfer", 1001, "exactly one of toAgentId, toSkill or toQueue is required", "trace-desk-1")
	check_refused(pending, 1001, "desk.transfer", false, "trace-desk-1")


func test_close_omits_what_was_left_blank() -> void:
	open()
	begin(client.desk.close, [{"sessionId": "s1"}])
	check_eq(body("desk.close"), {"sessionId": "s1"})


func test_close_sends_invite_rating_when_it_was_said() -> void:
	open()
	begin(client.desk.close, [{"sessionId": "s1", "disposition": ImEnums.DeskDisposition.ToLead,
			"tags": ["billing", "refund"], "summary": "passed to sales", "inviteRating": false}])
	check_eq(body("desk.close"), {"sessionId": "s1", "disposition": "to-lead", "tags": ["billing", "refund"],
			"summary": "passed to sales", "inviteRating": false})


func test_rate_omits_what_the_survey_did_not_ask() -> void:
	open()
	begin(client.desk.rate, [{"sessionId": "s1", "score": 5}])
	check_eq(body("desk.rate"), {"sessionId": "s1", "score": 5})


func test_rate_carries_the_whole_survey() -> void:
	open()
	var survey := {"sessionId": "s1", "score": 2, "resolved": false, "starTags": ["slow", "wrong answer"],
			"comment": "took twenty minutes"}
	begin(client.desk.rate, [survey.duplicate()])
	check_eq(body("desk.rate"), survey)


func test_request_has_an_empty_body_and_returns_the_session() -> void:
	open()
	var session: Dictionary = round_trip(client.desk.request, [], "desk.request", {}, {
		"sessionId": "ds_1", "appId": "demo", "customerId": "v_01hh", "conversationId": "c1", "state": 0,
		"priority": 0, "queuedAt": 1755000000000, "history": [], "tags": [], "ratingTags": [], "star": false,
		"responseSamples": []})
	check_eq(session.sessionId, "ds_1")
	check_eq(session.state, ImEnums.DeskSessionState.Queued)
	check(not session.has("agentId"), "an unassigned session has no agent")


func test_queue_has_no_body_and_no_average_without_data() -> void:
	open()
	var view: Dictionary = round_trip(client.desk.queue, [], "desk.queue", {}, {"waiting": 3, "assigned": 5,
			"availableAgents": 2, "headWaitSeconds": 91, "waitingBySkill": {"billing": 3}})
	check(not view.has("avgFirstResponseSeconds"), "missing is not 0")
	check_eq(view.headWaitSeconds, 91)


func test_accept_reports_an_empty_queue_as_1002() -> void:
	open()
	var pending := begin(client.desk.accept)
	check_eq(body("desk.accept"), {})
	refuse("desk.accept", 1002, "the queue is empty")
	check_refused(pending, 1002, "desk.accept")


func test_accept_reports_capacity_as_1205() -> void:
	open()
	var pending := begin(client.desk.accept, [{"sessionId": "ds_9"}])
	check_eq(body("desk.accept"), {"sessionId": "ds_9"})
	refuse("desk.accept", 1205, "you are at your declared capacity")
	check_refused(pending, 1205, "desk.accept")


func test_status_is_sent_as_a_number() -> void:
	open()
	begin(client.desk.status, [{"status": ImEnums.AgentStatus.Available, "maxConcurrent": 4}])
	check_eq(body("desk.status"), {"status": 1, "maxConcurrent": 4})


func test_suggest_returns_the_drafts_or_1203() -> void:
	open()
	check_eq(round_trip(client.desk.suggest, [{"sessionId": "ds_1"}], "desk.suggest", {"sessionId": "ds_1"},
			["one", "two"]), ["one", "two"])
	var refused := begin(client.desk.suggest, [{"sessionId": "ds_2"}])
	refuse("desk.suggest", 1203, "no LLM is configured")
	check_refused(refused, 1203, "desk.suggest")


func test_canned_takes_no_filter_and_reads_the_scope_back() -> void:
	open()
	var replies: Array = round_trip(client.desk.canned, [], "desk.canned", {},
			[{"id": "cr_1", "title": "Greeting", "content": "Hello!", "scope": "all", "updatedAt": 1}])
	check_eq(replies[0].scope, ImEnums.DeskCannedReplyScope.All)


# ----------------------------------------------------------------- evt.desk

func test_knows_exactly_the_changes_the_server_declares() -> void:
	var changes: Array = inventory().deskChanges.values()
	check_eq((ImEnums.DeskSessionChange as GDScript).get_script_constant_map().values(), changes)
	check_eq(changes.size(), 13)
	for change: String in changes:
		check(ImDeskEvents.is_known_change(change), change)
	check(not ImDeskEvents.is_known_change("something-newer"), "an unknown change")


func test_a_session_event_keeps_fields_this_build_does_not_know() -> void:
	open()
	var seen := []
	client.on_desk_event(seen.append)
	var event := {"event": "desk.session", "change": "overdue", "session": {"sessionId": "ds_1", "state": 1},
			"kind": "first-response", "assignedAt": 1755000000000, "minutes": 5, "somethingNewer": "kept"}
	socket().push("evt.desk", event)
	step()
	check_eq(seen, [event])


func test_a_release_may_have_no_session_and_an_agent_event_has_none() -> void:
	open()
	var seen := []
	client.on_desk_event(seen.append)
	socket().push("evt.desk", {"event": "desk.session", "change": "released", "session": null,
			"reason": "shift ended", "forced": true})
	socket().push("evt.desk",
			{"event": "desk.agent", "change": "takeover", "connectionId": "cn_2", "memberId": "m_7"})
	step()
	check_eq([seen[0].session, seen[0].forced], [null, true])
	check_eq(seen[1], {"event": "desk.agent", "change": "takeover", "connectionId": "cn_2", "memberId": "m_7"})


func test_drops_what_is_not_a_desk_event() -> void:
	for data: Variant in [null, {"change": "assigned"}, {"event": "desk.session"}]:
		check_eq(ImDeskEvents.read(data), null, str(data))


# ------------------------------------------------------------------ notices

func test_reads_all_seven_notices() -> void:
	var base := {"sessionId": "ds_1", "customerId": "v_1", "skill": null}
	for extras: Dictionary in [
		{"code": 1801, "skill": "billing"},
		{"code": 1802, "agentId": "a_7"},
		{"code": 1803, "agentId": "a_8", "fromAgentId": "a_7"},
		{"code": 1804, "reason": "timeout"},
		{"code": 1805, "previousAgentId": "a_7"},
		{"code": 1806, "waitedSeconds": 903},
		{"code": 1807, "windowHours": 24, "askResolved": true, "starTags": ["slow", "wrong answer"]},
	]:
		check_eq(ImDeskEvents.read_notification(notice(extras)), base.merged(extras, true), str(extras.code))


func test_reads_a_count_written_as_a_string() -> void:
	check_eq(ImDeskEvents.read_notification(notice({"code": 1806, "waitedSeconds": "903"})).waitedSeconds, 903)


func test_leaves_an_ordinary_message_alone() -> void:
	check_eq(ImDeskEvents.read_notification(notice({"code": 1801}).merged({"contentType": 1}, true)), null)
	check_eq(ImDeskEvents.read_notification(notice({"text": "hello"})), null, "a notification without a code")
	check_eq(ImDeskEvents.read_notification({}), null)


func test_refuses_codes_outside_the_seven() -> void:
	for code: int in [1800, 1808, 1500]:
		check_eq(ImDeskEvents.read_notification(notice({"code": code})), null, str(code))

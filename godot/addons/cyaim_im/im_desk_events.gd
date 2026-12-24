class_name ImDeskEvents
extends RefCounted
## The customer service payloads that are not a reply: `evt.desk` frames, and the notices that arrive as
## ordinary messages.

const _Enums := preload("im_enums.gd")
const _Json := preload("im_json.gd")

## Keys of ImModels.DeskRequest `context` that the customer service product reads. Any others are shown to
## the agent as they are.
class ContextKeys:
	const Channel := "desk.channel"
	const VisitorId := "desk.visitorId"
	const DeskId := "desk.deskId"
	const GroupId := "desk.groupId"
	## Set to OriginBot when a bot handed the customer over.
	const Origin := "origin"
	const OriginBot := "bot"
	const Page := "desk.page"
	const VisitorName := "desk.visitorName"
	const VisitorEmail := "desk.visitorEmail"


## Reads an `evt.desk` payload, or null when it is not one. Look at `event` first:
##
## - `desk.session`: `change` (ImEnums.DeskSessionChange, or a newer value), `session`
##   (ImModels.DeskSession, null when a supervisor took it away) and whatever that change adds: `message`,
##   `reason`, `forced`, `note`, `author`, `kind`, `assignedAt`, `minutes`, `silentSince`, `star`.
## - `desk.agent`: `change` `takeover`, `connectionId` of the workbench that won, `memberId`. There is no
##   session. A workbench on any other connection has lost.
static func read(data: Variant) -> Variant:
	if not data is Dictionary:
		return null
	match data.get("event"):
		"desk.agent":
			var event := {"event": "desk.agent"}
			for key: String in ["change", "connectionId", "memberId"]:
				event[key] = data[key] if data.get(key) is String else ""
			return event
		"desk.session":
			return data.duplicate() if data.get("change") is String else null
	return null


## Whether this build knows a `change` value. There is no right way to draw one it does not.
static func is_known_change(change: String) -> bool:
	return change in (_Enums.DeskSessionChange as GDScript).get_script_constant_map().values()


## Reads the customer service notice out of a message, or null when it is an ordinary message. Call it
## before drawing a message as chat.
##
## Always has `code` (ImEnums.DeskNotificationCode), `sessionId`, `customerId` and `skill` (may be null),
## and `agentId` once there is one. Besides those: Transferred has `fromAgentId`; Closed may have
## `resolution`, and `reason` `timeout`; Requeued has `previousAgentId`; Abandoned has `waitedSeconds`;
## RatingRequested has `windowHours`, `askResolved` and `starTags`, and is answered with
## ImDeskApi.rate().
static func read_notification(message: Dictionary) -> Variant:
	# The content type too: error codes use the same numbers.
	if message.get("contentType") != _Enums.MessageContentType.Notification:
		return null
	var content: Variant = message.get("content")
	if not content is Dictionary:
		return null
	var codes := _Enums.DeskNotificationCode
	var code := _Json.as_long(content.get("code"), -1)
	if code < codes.Queued or code > codes.RatingRequested:
		return null

	var notice := {
		"code": code,
		"sessionId": _Json.as_id(content.get("sessionId")),
		"customerId": _Json.as_id(content.get("customerId")),
		"skill": content.skill if content.get("skill") is String else null,
	}
	if content.get("agentId") is String and not content.agentId.is_empty():
		notice.agentId = content.agentId

	match code:
		codes.Transferred:
			notice.fromAgentId = _Json.as_id(content.get("fromAgentId"))
		codes.Closed:
			for key: String in ["resolution", "reason"]:
				if content.get(key) is String:
					notice[key] = content[key]
		codes.Requeued:
			notice.previousAgentId = _Json.as_id(content.get("previousAgentId"))
		codes.Abandoned:
			notice.waitedSeconds = _Json.as_long(content.get("waitedSeconds"))
		codes.RatingRequested:
			notice.windowHours = _Json.as_long(content.get("windowHours"))
			notice.askResolved = content.get("askResolved") is bool and content.askResolved
			var tags: Array = content.starTags if content.get("starTags") is Array else []
			notice.starTags = tags.filter(func(tag: Variant) -> bool: return tag is String)
	return notice

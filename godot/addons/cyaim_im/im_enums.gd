class_name ImEnums
extends RefCounted
## The values of the wire, as in `ImEnums.MessageContentType.Image`. The enums are numbers on the wire and
## open: keep a value you do not know as it is. The classes below them are strings. The platform is in
## ImPlatform.

enum AgentStatus { Offline = 0, Available = 1, Busy = 2, Away = 3 }
enum ApplicationStatus { Pending = 0, Accepted = 1, Rejected = 2, Expired = 3 }
enum ConversationType { Single = 1, Group = 2, ChatRoom = 3, System = 4, Assistant = 5 }
enum DeskSessionState { Queued = 0, Assigned = 1, Closed = 2, Abandoned = 3, Bot = 4 }
enum GroupInviteMode { AllMembers = 0, AdminsOnly = 1, Forbidden = 2 }
enum GroupJoinMode { FreeAccess = 0, NeedApproval = 1, Forbidden = 2 }
enum GroupRole { Member = 1, Admin = 2, Owner = 3 }
enum GroupType { Normal = 1, Super = 2, ChatRoom = 3 }
enum MessageContentType {
	Text = 1, Image = 2, Voice = 3, Video = 4, File = 5, Location = 6, Card = 7, Merged = 8,
	Notification = 9, Tip = 10, Recall = 11, Stream = 12, Custom = 100,
}
enum MessagePriority { Low = 0, Normal = 1, High = 2 }
enum MessageStatus { Sending = 0, Sent = 1, Delivered = 2, Read = 3, Failed = 4 }
enum MultiLoginPolicy { AllowAll = 0, OnePerPlatform = 1, OneMobileOneDesktopOneWeb = 2, SingleDevice = 3 }
enum MuteMode { Normal = 0, NoPush = 1, Silent = 2 }
enum DeskNotificationCode {
	Queued = 1801, Assigned = 1802, Transferred = 1803, Closed = 1804, Requeued = 1805, Abandoned =
	1806, RatingRequested = 1807,
}


class DeskEndReason:
	const BotResolved := "bot-resolved"
	const BotHandoff := "bot-handoff"
	const Human := "human"
	const Abandoned := "abandoned"
	const Timeout := "timeout"


class DeskSessionChange:
	const Assigned := "assigned"
	const Released := "released"
	const Closed := "closed"
	const Summary := "summary"
	const Message := "message"
	const Note := "note"
	const Tag := "tag"
	const Snooze := "snooze"
	const Whisper := "whisper"
	const Typing := "typing"
	const Inactive := "inactive"
	const Overdue := "overdue"
	const Takeover := "takeover"


class DeskDisposition:
	const Resolved := "resolved"
	const Unresolved := "unresolved"
	const Invalid := "invalid"
	const ToLead := "to-lead"


class DeskCannedReplyScope:
	const Personal := "personal"
	const Group := "group"
	const All := "all"


class KbArticleState:
	const Draft := "draft"
	const Published := "published"


class DeskNoteKind:
	const Note := "note"
	const Transfer := "transfer"
	const Summary := "summary"
	const Whisper := "whisper"

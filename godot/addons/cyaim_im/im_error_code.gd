class_name ImErrorCode
extends RefCounted
## Business result codes. Published API, never renumbered: branch on the number, never on the message.
##
## One code per line, named exactly as the server names it, because a parity test in the platform
## repository reads this file and compares it with the server's own table.

const Ok := 0

# 1000-1099 generic
const InternalError := 1000
const InvalidArgument := 1001
const NotFound := 1002
const RateLimited := 1003
## Raised for a request in flight it means "outcome unknown": the command may have run (CONTRACT §7.4).
const Timeout := 1004
const ServiceUnavailable := 1005
const Conflict := 1006
const PayloadTooLarge := 1007
## This deployment does not have that endpoint. Not the same thing as NotFound.
const UnsupportedOperation := 1008

# 1100-1199 auth
const Unauthorized := 1100
const TokenExpired := 1101
const TokenInvalid := 1102
const Forbidden := 1103
const UserBanned := 1104
const SignatureInvalid := 1105
const ReplayDetected := 1106
const KickedByOtherDevice := 1107
## The page's origin is not on the app's web allowlist, a console setting. Neither a retry nor a new token helps.
const OriginNotAllowed := 1109

# 1200-1299 tenant and quota
const AppNotFound := 1200
const AppDisabled := 1201
const QuotaExceeded := 1202
## A tenant can switch a feature on at runtime: report it every time, never remember it.
const FeatureNotEnabled := 1203
const PlanExpired := 1204
const ConcurrencyLimitExceeded := 1205

# 1300-1399 user and relationship
const UserNotFound := 1300
const UserAlreadyExists := 1301
const NotFriend := 1302
const BlockedByPeer := 1303
const BlockedPeer := 1304
const FriendRequestNotFound := 1305
const FriendLimitExceeded := 1306
const CannotAddSelf := 1307

# 1400-1499 message
const MessageNotFound := 1400
const MessageTooLong := 1401
const ModerationRejected := 1402
const RecallWindowExpired := 1403
const RecallForbidden := 1404
const EditWindowExpired := 1405
const DuplicateClientMessageId := 1406
const ConversationNotFound := 1407
const SenderMuted := 1408
const UnsupportedContentType := 1409
const ReceiptDisabled := 1410

# 1500-1599 group
const GroupNotFound := 1500
const GroupDismissed := 1501
const GroupFull := 1502
const NotGroupMember := 1503
const NoGroupPermission := 1504
const GroupMuted := 1505
const MemberMuted := 1506
const AlreadyGroupMember := 1507
const JoinNeedsApproval := 1508
const JoinForbidden := 1509
const InviteForbidden := 1510
const CannotOperateOwner := 1511
const ApplicationNotFound := 1512

# 1600-1699 chat room
const RoomNotFound := 1600
const RoomFull := 1601
const NotInRoom := 1602
const RoomMuted := 1603

# 1700-1799 media and storage
const UploadFailed := 1700
const FileTypeNotAllowed := 1701
const FileTooLarge := 1702
const StorageQuotaExceeded := 1703

# 2100-2199 tenant lifecycle
## Unpaid, say. Terminal for a call, held for gap repair (CONTRACT §7.3).
const AppSuspended := 2101
## Deleted but still restorable, unlike AppNotFound. Held for gap repair too.
const AppDeleted := 2102

const PushDeliveryNotFound := 2401

# 2500-2599 customer-service desk. None of these answers a socket call: they belong to the HTTP
# surfaces around it, and are named so that a number read off a support ticket can be searched for.
const DeskNotFound := 2500
const DeskLimitReached := 2501
const SeatExhausted := 2502
const NotSessionHolder := 2503
## 1500 already carries the name GroupNotFound.
const DeskGroupNotFound := 2504
const DeskReadonly := 2505
const BindingConflict := 2506
const VisitorTokenInvalid := 2507
const WidgetOriginDenied := 2508
const AgentNotEnabled := 2509
const ChannelWindowExhausted := 2510
const TransferDeclined := 2511

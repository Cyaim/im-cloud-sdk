class_name ImModels
extends RefCounted
## Every payload of the typed methods, field by field. Payloads are plain Dictionaries; this is where
## their fields are listed, under the names the server uses.
##
## A type ending in `?` may be missing, and in a reply may also be null. Leave out what you do not want to
## send: a missing field and an empty one can mean different things. Names that are not a Godot type are
## another constant here, or an enum in ImEnums.
##
## Field names are case-sensitive, and the server ignores one it does not know. In debug builds the typed
## methods print a warning for a field that is not listed here.

const HeartbeatResult := {
	"serverTime": "int",
	"intervalSeconds": "int",
	"healed": "bool",
	"connectionId": "String",
	"nodeId": "String",
}

const ReauthRequest := {
	"token": "String",
}

const ResumeRequest := {
	"convSeqs": "Dictionary[String, int]?",
	"conversationCursor": "int?",
	"cursor": "String?",
	"limit": "int?",
}

const ResumeResult := {
	"conversations": "Array[ConversationView]",
	"nextCursor": "String?",
	"hasMore": "bool",
	"gapsFrom": "Dictionary[String, int]",
	"serverTime": "int",
}

const RecallInfo := {
	"operatorId": "String",
	"recallTime": "int",
	"byAdmin": "bool",
	"reason": "String?",
}

const EditInfo := {
	"operatorId": "String",
	"editTime": "int",
	"version": "int",
}

const PushConfig := {
	"title": "String?",
	"body": "String?",
	"sound": "String?",
	"payload": "Dictionary[String, String]?",
	"badgeCount": "bool?",
	"channelId": "String?",
}

const MessageOptions := {
	"persistent": "bool?",
	"updateConversation": "bool?",
	"countUnread": "bool?",
	"offlinePush": "bool?",
	"pushConfig": "PushConfig?",
	"needReceipt": "bool?",
	"priority": "MessagePriority?",
	"onlineOnly": "bool?",
	"noSelfSync": "bool?",
	"expireIn": "int?",
	"moderationBypass": "bool?",
}

const ImMessage := {
	"appId": "String",
	"conversationId": "String",
	"conversationType": "ConversationType",
	"seq": "int",
	"messageId": "String",
	"clientMsgId": "String",
	"senderId": "String",
	"senderPlatform": "Platform",
	"contentType": "MessageContentType",
	"content": "Dictionary",
	"searchText": "String?",
	"mentionAll": "bool?",
	"mentionedUserIds": "Array[String]?",
	"quoteMessageId": "String?",
	"threadRootId": "String?",
	"options": "MessageOptions?",
	"status": "MessageStatus?",
	"recalled": "RecallInfo?",
	"edited": "EditInfo?",
	"reactions": "Dictionary[String, Array[String]]?",
	"deletedForUsers": "Array[String]?",
	"sendTime": "int",
	"createTime": "int",
	"expireAt": "int?",
	"extensions": "Dictionary?",
}

const MessageBrief := {
	"messageId": "String",
	"seq": "int",
	"senderId": "String",
	"contentType": "MessageContentType",
	"digest": "String",
	"createTime": "int",
	"recalled": "bool",
}

const SendMessageRequest := {
	"conversationId": "String?",
	"receiverId": "String?",
	"groupId": "String?",
	"conversationType": "ConversationType?",
	"clientMsgId": "String?",
	"contentType": "MessageContentType?",
	"content": "Dictionary",
	"mentionAll": "bool?",
	"mentionedUserIds": "Array[String]?",
	"quoteMessageId": "String?",
	"threadRootId": "String?",
	"options": "MessageOptions?",
	"sendTime": "int?",
	"extensions": "Dictionary?",
}

const SendMessageResult := {
	"messageId": "String",
	"seq": "int",
	"conversationId": "String",
	"clientMsgId": "String",
	"createTime": "int",
	"deduplicated": "bool?",
	"contentModified": "bool?",
}

const SyncMessagesRequest := {
	"conversationId": "String",
	"fromSeq": "int?",
	"toSeq": "int?",
	"limit": "int?",
	"ascending": "bool?",
}

const SyncMessagesResult := {
	"conversationId": "String",
	"messages": "Array[ImMessage]",
	"maxSeq": "int",
	"minSeq": "int",
	"hasMore": "bool",
}

const HistoryRequest := {
	"conversationId": "String",
	"beforeSeq": "int?",
	"limit": "int?",
}

const RecallMessageRequest := {
	"conversationId": "String",
	"messageId": "String",
	"reason": "String?",
}

const DeleteMessagesRequest := {
	"conversationId": "String",
	"messageIds": "Array[String]",
	"forEveryone": "bool?",
}

const EditMessageRequest := {
	"conversationId": "String",
	"messageId": "String",
	"content": "Dictionary",
}

const ForwardMessagesRequest := {
	"sourceConversationId": "String",
	"messageIds": "Array[String]",
	"targetConversationIds": "Array[String]",
	"merge": "bool?",
	"mergeTitle": "String?",
	"clientMsgId": "String?",
}

const ReactRequest := {
	"conversationId": "String",
	"messageId": "String",
	"emoji": "String",
	"add": "bool?",
}

const ReceiptRequest := {
	"conversationId": "String",
	"messageIds": "Array[String]",
}

const TypingRequest := {
	"conversationId": "String",
	"typing": "bool?",
}

const ConversationMessageRequest := {
	"conversationId": "String",
	"messageId": "String",
}

const PageRequest := {
	"cursor": "String?",
	"limit": "int?",
}

const SearchMessagesRequest := {
	"keyword": "String",
	"conversationId": "String?",
	"contentTypes": "Array[MessageContentType]?",
	"senderId": "String?",
	"startTime": "int?",
	"endTime": "int?",
	"cursor": "String?",
	"limit": "int?",
}

const ReceiptDetailRequest := {
	"conversationId": "String",
	"messageId": "String",
}

const MessageReceipt := {
	"appId": "String",
	"conversationId": "String",
	"messageId": "String",
	"readUserIds": "Array[String]",
	"readCount": "int",
	"totalCount": "int",
	"updatedAt": "int",
}

const PinnedMessage := {
	"messageId": "String",
	"seq": "int",
	"pinnedBy": "String",
	"pinnedAt": "int",
	"brief": "MessageBrief?",
}

const ConversationSetting := {
	"pinned": "bool?",
	"muted": "MuteMode?",
	"draft": "String?",
	"tags": "Array[String]?",
	"extensions": "Dictionary?",
}

const ConversationView := {
	"conversationId": "String",
	"type": "ConversationType",
	"lastMessage": "MessageBrief?",
	"maxSeq": "int",
	"readSeq": "int",
	"unreadCount": "int",
	"pinned": "bool",
	"muted": "MuteMode",
	"draft": "String?",
	"tags": "Array[String]?",
	"manuallyUnread": "bool?",
	"updatedAt": "int",
	"peer": "UserProfile?",
	"group": "Group?",
	"extensions": "Dictionary?",
}

const ListConversationsRequest := {
	"updatedAfter": "int?",
	"cursor": "String?",
	"limit": "int?",
}

const ConversationIdRequest := {
	"conversationId": "String",
}

const ReadRequest := {
	"conversationId": "String",
	"readSeq": "int",
}

const UpdateConversationSettingRequest := {
	"conversationId": "String",
	"setting": "ConversationSetting?",
}

const MarkUnreadRequest := {
	"conversationId": "String",
	"unread": "bool?",
}

const UserProfile := {
	"appId": "String",
	"userId": "String",
	"nickname": "String?",
	"avatar": "String?",
	"gender": "int?",
	"birthday": "String?",
	"signature": "String?",
	"phoneHash": "String?",
	"emailHash": "String?",
	"silencedUntil": "int?",
	"banned": "bool?",
	"multiLoginOverride": "MultiLoginPolicy?",
	"createdAt": "int",
	"updatedAt": "int",
	"extensions": "Dictionary?",
	"isTest": "bool?",
	"kind": "String?",
}

const UserIdRequest := {
	"userId": "String",
}

const UserIdsRequest := {
	"userIds": "Array[String]",
}

const UpdateProfileRequest := {
	"patch": "Dictionary",
}

const PresenceState := {
	"userId": "String",
	"online": "bool",
	"platforms": "Array[Platform]",
	"lastSeen": "int",
	"customStatus": "String?",
}

const SubscribePresenceRequest := {
	"userIds": "Array[String]",
	"ttlSeconds": "int?",
}

const SetStatusRequest := {
	"status": "String?",
}

const Friend := {
	"appId": "String",
	"userId": "String",
	"friendUserId": "String",
	"remark": "String?",
	"tags": "Array[String]?",
	"source": "String?",
	"addTime": "int",
	"extensions": "Dictionary?",
}

const FriendRequest := {
	"appId": "String",
	"fromUserId": "String",
	"toUserId": "String",
	"greeting": "String?",
	"source": "String?",
	"status": "ApplicationStatus",
	"handleReason": "String?",
	"createdAt": "int",
	"handledAt": "int?",
}

const BlockEntry := {
	"appId": "String",
	"userId": "String",
	"blockedUserId": "String",
	"createdAt": "int",
	"reason": "String?",
}

const CursorRequest := {
	"cursor": "String?",
	"limit": "int?",
}

const AddFriendRequest := {
	"userId": "String",
	"greeting": "String?",
	"source": "String?",
}

const HandleFriendRequest := {
	"fromUserId": "String",
	"accept": "bool",
	"reason": "String?",
}

const FriendRequestListRequest := {
	"incoming": "bool?",
	"cursor": "String?",
	"limit": "int?",
}

const BlockRequest := {
	"userId": "String",
	"reason": "String?",
}

const SetRemarkRequest := {
	"userId": "String",
	"remark": "String?",
	"tags": "Array[String]?",
}

const Group := {
	"appId": "String",
	"groupId": "String",
	"type": "GroupType",
	"name": "String",
	"avatar": "String?",
	"introduction": "String?",
	"announcement": "String?",
	"announcementUpdatedAt": "int?",
	"ownerId": "String",
	"memberCount": "int",
	"maxMemberCount": "int",
	"joinMode": "GroupJoinMode",
	"inviteMode": "GroupInviteMode",
	"muteAll": "bool",
	"muteEndTime": "int?",
	"dismissed": "bool",
	"createdAt": "int",
	"updatedAt": "int",
	"extensions": "Dictionary?",
}

const GroupMember := {
	"appId": "String",
	"groupId": "String",
	"userId": "String",
	"role": "GroupRole",
	"nickname": "String?",
	"muteEndTime": "int?",
	"joinTime": "int",
	"joinSource": "String?",
	"extensions": "Dictionary?",
}

const CreateGroupRequest := {
	"groupId": "String?",
	"name": "String",
	"avatar": "String?",
	"introduction": "String?",
	"type": "GroupType?",
	"memberIds": "Array[String]?",
	"joinMode": "GroupJoinMode?",
	"inviteMode": "GroupInviteMode?",
	"maxMemberCount": "int?",
	"extensions": "Dictionary?",
}

const GroupIdRequest := {
	"groupId": "String",
}

const UpdateGroupRequest := {
	"name": "String?",
	"avatar": "String?",
	"introduction": "String?",
	"joinMode": "GroupJoinMode?",
	"inviteMode": "GroupInviteMode?",
	"maxMemberCount": "int?",
	"extensions": "Dictionary?",
}

const UpdateGroupCommand := {
	"groupId": "String",
	"update": "UpdateGroupRequest?",
}

const GroupCursorRequest := {
	"groupId": "String",
	"cursor": "String?",
	"limit": "int?",
}

const GroupMembersRequest := {
	"groupId": "String",
	"userIds": "Array[String]",
	"reason": "String?",
}

const JoinGroupRequest := {
	"groupId": "String",
	"reason": "String?",
}

const GroupApplication := {
	"appId": "String",
	"groupId": "String",
	"applicantId": "String",
	"inviterId": "String?",
	"reason": "String?",
	"status": "ApplicationStatus",
	"handlerId": "String?",
	"handleReason": "String?",
	"createdAt": "int",
	"handledAt": "int?",
}

const TransferOwnerRequest := {
	"groupId": "String",
	"newOwnerId": "String",
}

const HandleApplicationRequest := {
	"groupId": "String",
	"applicantId": "String",
	"accept": "bool",
	"reason": "String?",
}

const SetRoleRequest := {
	"groupId": "String",
	"userId": "String",
	"role": "GroupRole",
}

const MuteGroupRequest := {
	"groupId": "String",
	"mute": "bool?",
	"untilMs": "int?",
}

const MuteMemberRequest := {
	"groupId": "String",
	"userId": "String",
	"untilMs": "int?",
}

const SetGroupNicknameRequest := {
	"groupId": "String",
	"userId": "String?",
	"nickname": "String?",
}

const AnnouncementRequest := {
	"groupId": "String",
	"announcement": "String?",
}

const UploadTicketRequest := {
	"fileName": "String",
	"contentType": "String",
	"size": "int?",
}

const MediaUploadTicket := {
	"objectKey": "String",
	"uploadUrl": "String",
	"downloadUrl": "String",
	"formFields": "Dictionary[String, String]?",
	"expiresAt": "int",
}

const DownloadUrlRequest := {
	"objectKey": "String",
	"lifetimeSeconds": "int?",
}

const RegisterPushTokenRequest := {
	"provider": "String",
	"token": "String",
	"language": "String?",
}

const PushClickedRequest := {
	"pushId": "String?",
	"messageId": "String?",
}

const SubmitReportRequest := {
	"targetUserId": "String",
	"conversationId": "String?",
	"messageId": "String?",
	"category": "String?",
	"note": "String?",
}

const ReportReceipt := {
	"reportId": "String",
	"createdAt": "int",
}

const DeskRequest := {
	"skill": "String?",
	"priority": "int?",
	"context": "Dictionary?",
}

const DeskResponseSample := {
	"customerAt": "int",
	"agentAt": "int",
	"agentId": "String?",
}

const DeskSessionSummary := {
	"issue": "String",
	"state": "String",
	"nextStep": "String",
	"generatedAt": "int",
	"model": "String",
}

const DeskSession := {
	"sessionId": "String",
	"appId": "String",
	"customerId": "String",
	"agentId": "String?",
	"conversationId": "String",
	"state": "DeskSessionState",
	"skill": "String?",
	"priority": "int",
	"queuedAt": "int",
	"assignedAt": "int?",
	"closedAt": "int?",
	"resolution": "String?",
	"context": "Dictionary?",
	"history": "Array[String]?",
	"firstAgentMessageAt": "int?",
	"rating": "int?",
	"ratingInvitedAt": "int?",
	"ratingComment": "String?",
	"ratedAt": "int?",
	"summary": "DeskSessionSummary?",
	"tags": "Array[String]?",
	"channel": "String?",
	"visitorId": "String?",
	"deskId": "String?",
	"groupId": "String?",
	"disposition": "DeskDisposition?",
	"endReason": "DeskEndReason?",
	"ratingReason": "String?",
	"ratingResolved": "bool?",
	"ratingTags": "Array[String]?",
	"star": "bool?",
	"snoozedUntil": "int?",
	"responseSamples": "Array[DeskResponseSample]?",
}

const DeskAcceptRequest := {
	"sessionId": "String?",
}

const DeskTransferRequest := {
	"sessionId": "String",
	"toAgentId": "String?",
	"toSkill": "String?",
	"toQueue": "bool?",
	"note": "String?",
}

const DeskCloseRequest := {
	"sessionId": "String",
	"resolution": "String?",
	"tags": "Array[String]?",
	"disposition": "DeskDisposition?",
	"summary": "String?",
	"inviteRating": "bool?",
}

const DeskStatusRequest := {
	"status": "AgentStatus",
	"maxConcurrent": "int?",
}

const DeskRateRequest := {
	"sessionId": "String",
	"score": "int",
	"resolved": "bool?",
	"starTags": "Array[String]?",
	"comment": "String?",
}

const DeskSuggestRequest := {
	"sessionId": "String",
}

const DeskCannedRequest := {
	"skill": "String?",
	"scope": "DeskCannedReplyScope?",
	"ownerMemberId": "String?",
}

const DeskCannedReply := {
	"id": "String",
	"title": "String",
	"content": "String",
	"skill": "String?",
	"scope": "DeskCannedReplyScope",
	"folder": "String?",
	"ownerMemberId": "String?",
	"updatedAt": "int",
}

const DeskQueueView := {
	"waiting": "int",
	"assigned": "int",
	"availableAgents": "int",
	"headWaitSeconds": "int",
	"avgFirstResponseSeconds": "float?",
	"waitingBySkill": "Dictionary[String, int]",
}

const DeskAgentView := {
	"agentId": "String",
	"status": "AgentStatus",
	"maxConcurrent": "int",
	"activeSessions": "int",
	"lastSeenAt": "int",
}

const DeskQueuePosition := {
	"sessionId": "String",
	"queued": "bool",
	"position": "int?",
	"minutes": "int?",
	"waitedSeconds": "int",
}

const KbArticle := {
	"id": "String",
	"title": "String",
	"body": "String",
	"tags": "Array[String]?",
	"retrieval": "String?",
	"category": "String?",
	"state": "KbArticleState?",
	"similarQuestions": "Array[String]?",
	"featured": "bool?",
	"updatedAt": "int",
}

const DeskNoteAuthor := {
	"memberId": "String",
	"name": "String?",
	"avatar": "String?",
}

const DeskNote := {
	"noteId": "String",
	"deskId": "String",
	"appId": "String",
	"sessionId": "String",
	"conversationId": "String?",
	"authorMemberId": "String?",
	"kind": "DeskNoteKind",
	"body": "String",
	"mentions": "Array[String]?",
	"at": "int",
}

const RoomIdRequest := {
	"roomId": "String",
}

const RoomCursorRequest := {
	"roomId": "String",
	"cursor": "String?",
	"limit": "int?",
}

const RoomMessage := {
	"clientMsgId": "String?",
	"contentType": "MessageContentType?",
	"content": "Dictionary",
	"mentionAll": "bool?",
	"mentionedUserIds": "Array[String]?",
	"options": "MessageOptions?",
	"sendTime": "int?",
	"extensions": "Dictionary?",
}

const RoomSendRequest := {
	"roomId": "String",
	"message": "RoomMessage",
}

const RoomMuteRequest := {
	"roomId": "String",
	"userId": "String?",
	"untilMs": "int?",
}

const RoomKickRequest := {
	"roomId": "String",
	"userId": "String",
}

const ChatRoom := {
	"appId": "String",
	"roomId": "String",
	"name": "String",
	"avatar": "String?",
	"ownerId": "String",
	"admins": "Array[String]",
	"maxOnline": "int",
	"historyBufferSize": "int",
	"rateLimitPerSecond": "int",
	"muteAll": "bool",
	"destroyed": "bool",
	"createdAt": "int",
	"extensions": "Dictionary?",
}

const RoomJoinResult := {
	"room": "ChatRoom",
	"onlineCount": "int",
	"recent": "Array[ImMessage]",
}

const BeginStreamRequest := {
	"conversationId": "String?",
	"receiverId": "String?",
	"groupId": "String?",
	"clientMsgId": "String",
	"contentType": "MessageContentType?",
	"placeholder": "Dictionary?",
	"options": "MessageOptions?",
	"extensions": "Dictionary?",
}

const StreamHandle := {
	"streamId": "String",
	"conversationId": "String",
	"startedAt": "int",
	"idleTimeoutSeconds": "int",
}

const StreamAppendRequest := {
	"streamId": "String",
	"delta": "String",
}

const CompleteStreamRequest := {
	"streamId": "String",
	"content": "Dictionary?",
	"extensions": "Dictionary?",
}

const StreamAbortRequest := {
	"streamId": "String",
	"reason": "String?",
}

const ScheduleRequest := {
	"sendAt": "int",
	"conversationId": "String?",
	"receiverId": "String?",
	"groupId": "String?",
	"conversationType": "ConversationType?",
	"clientMsgId": "String?",
	"contentType": "MessageContentType?",
	"content": "Dictionary",
	"mentionAll": "bool?",
	"mentionedUserIds": "Array[String]?",
	"quoteMessageId": "String?",
	"threadRootId": "String?",
	"extensions": "Dictionary?",
}

const ScheduledMessage := {
	"scheduleId": "String",
	"appId": "String",
	"senderId": "String",
	"conversationId": "String",
	"sendAt": "int",
	"createdAt": "int",
	"messageId": "String?",
	"error": "String?",
}

const ScheduleIdRequest := {
	"scheduleId": "String",
}

const ConversationFolder := {
	"folderId": "String",
	"name": "String",
	"order": "int",
	"tags": "Array[String]",
	"unreadOnly": "bool",
	"types": "Array[ConversationType]?",
}

const UpsertFolderRequest := {
	"folderId": "String?",
	"name": "String",
	"order": "int?",
	"tags": "Array[String]?",
	"unreadOnly": "bool?",
	"types": "Array[ConversationType]?",
}

const FolderIdRequest := {
	"folderId": "String",
}

const TranslateRequest := {
	"conversationId": "String",
	"messageIds": "Array[String]",
	"targetLanguage": "String",
	"sourceLanguage": "String?",
}

const TranslationResult := {
	"targetLanguage": "String",
	"items": "Array[TranslatedMessage]",
}

const TranslatedMessage := {
	"messageId": "String",
	"text": "String?",
	"cached": "bool",
	"error": "String?",
}

const SignedPreKey := {
	"keyId": "String",
	"publicKey": "String",
	"signature": "String",
	"createdAt": "int?",
}

const OneTimePreKey := {
	"keyId": "String",
	"publicKey": "String",
}

const PublishKeysRequest := {
	"identityKey": "String",
	"signedPreKey": "SignedPreKey",
	"oneTimePreKeys": "Array[OneTimePreKey]?",
	"algorithm": "String?",
}

const UploadOneTimeKeysRequest := {
	"keys": "Array[OneTimePreKey]",
}

const RemainingKeysRequest := {
	"deviceId": "String?",
}

const ClaimBundleRequest := {
	"userId": "String",
	"deviceId": "String",
}

const PreKeyBundle := {
	"userId": "String",
	"deviceId": "String",
	"identityKey": "String",
	"signedPreKey": "SignedPreKey",
	"oneTimePreKey": "OneTimePreKey?",
	"algorithm": "String",
}

const DeviceKeysRequest := {
	"userId": "String?",
}

const DeviceKeyInfo := {
	"deviceId": "String",
	"platform": "Platform",
	"identityKey": "String",
	"publishedAt": "int",
	"remainingOneTimeKeys": "int",
}

const RevokeDeviceRequest := {
	"deviceId": "String",
}

const SafetyNumberRequest := {
	"peerUserId": "String",
}

const PendingDeviceLog := {
	"requestId": "String",
	"uploadUrl": "String",
	"formFields": "Dictionary[String, String]?",
	"objectKey": "String",
	"expiresAt": "int",
	"maxBytes": "int",
	"reason": "String",
}

const DeviceLogAnswer := {
	"requestId": "String",
	"uploaded": "bool",
	"sizeBytes": "int",
	"coveredFromMs": "int?",
	"volatile": "bool",
	"detail": "String?",
}

const PagedResult := {
	"items": "Array",
	"nextCursor": "String?",
	"hasMore": "bool",
	"total": "int?",
}

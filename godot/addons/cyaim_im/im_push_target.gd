class_name ImPushTarget
extends RefCounted
## Server-initiated event names. A parity test in the platform repository compares this table with
## the server's: one target per line, and no other quoted target name in this file.

const Message := "evt.message"
const MessageUpdate := "evt.messageUpdate"
const ConversationUpdate := "evt.conversationUpdate"
const Read := "evt.read"
const Typing := "evt.typing"
const Presence := "evt.presence"
const Friend := "evt.friend"
const Group := "evt.group"
const System := "evt.system"
const Stream := "evt.stream"
const Desk := "evt.desk"
const Kick := "conn.kick"

class_name ImMsgApi
extends "im_api.gd"
## Messages. Reached as `ImClient.msg`.

var _remember_own_send: Callable


func _init(start: Callable, remember_own_send := Callable()) -> void:
	super(start)
	_remember_own_send = remember_own_send


## `msg.send`. Safe to repeat with the same `clientMsgId`, which is filled in when missing, as are
## `contentType` (text) and `sendTime`. Takes ImModels.SendMessageRequest. Returns
## ImModels.SendMessageResult.
func send(request: Dictionary, options: _Options = null) -> _Result:
	var result := await _call("msg.send", _fill_in(request), options, _Models.SendMessageRequest)
	if result.ok and result.data is Dictionary:
		_repair(result.data, ["seq"], ["messageId"])
		# The server does not push a message back to the connection that sent it, so this reply is the
		# only sign of the seq it took.
		if _remember_own_send.is_valid():
			_remember_own_send.call(result.data)
	return result


## `msg.sync`. A range of seqs. Page on `hasMore`: messages hidden from this user are left out, so a page
## can be short, even empty, with more behind it. Takes ImModels.SyncMessagesRequest. Returns
## ImModels.SyncMessagesResult.
func sync(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("msg.sync", request, options, _Models.SyncMessagesRequest)


## `msg.history`. Pages backwards. `beforeSeq` is the oldest seq you hold. Takes ImModels.HistoryRequest.
## Returns ImModels.PagedResult of ImModels.ImMessage.
func history(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("msg.history", request, options, _Models.HistoryRequest)


## `msg.recall`. Takes a message back for everyone. Takes ImModels.RecallMessageRequest. Returns nothing.
func recall(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("msg.recall", request, options, _Models.RecallMessageRequest)


## `msg.delete`. Deletes for this user. `forEveryone` needs a permission the server checks. Takes
## ImModels.DeleteMessagesRequest. Returns nothing.
func delete(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("msg.delete", request, options, _Models.DeleteMessagesRequest)


## `msg.edit`. Replaces the content of a message. Takes ImModels.EditMessageRequest. Returns nothing.
func edit(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("msg.edit", request, options, _Models.EditMessageRequest)


## `msg.forward`. One result per target conversation, in the order given. The forwarded messages also arrive
## through ImClient.message_received, so nothing is recorded against a cursor here. Takes
## ImModels.ForwardMessagesRequest. Returns Array[ImModels.SendMessageResult].
func forward(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("msg.forward", request, options, _Models.ForwardMessagesRequest)


## `msg.react`. `add` false takes the reaction back. Takes ImModels.ReactRequest. Returns nothing.
func react(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("msg.react", request, options, _Models.ReactRequest)


## `msg.receipt`. Reports messages as read one by one. conv.read is the position of the whole conversation.
## Takes ImModels.ReceiptRequest. Returns nothing.
func receipt(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("msg.receipt", request, options, _Models.ReceiptRequest)


## `msg.typing`. Never stored. 1203 when the application has it off. Takes ImModels.TypingRequest. Returns
## nothing.
func typing(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("msg.typing", request, options, _Models.TypingRequest)


## `msg.pin`. Pins for everyone in the conversation. Takes ImModels.ConversationMessageRequest. Returns
## nothing.
func pin(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("msg.pin", request, options, _Models.ConversationMessageRequest)


## `msg.unpin`. Succeeds when nothing was pinned. Takes ImModels.ConversationMessageRequest. Returns
## nothing.
func unpin(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("msg.unpin", request, options, _Models.ConversationMessageRequest)


## `msg.pins`. The pinned messages, newest first. An array, not a page. Takes
## ImModels.ConversationIdRequest. Returns Array[ImModels.PinnedMessage].
func pins(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("msg.pins", request, options, _Models.ConversationIdRequest)


## `msg.favourite`. Bookmarks a message for this user alone. Takes ImModels.ConversationMessageRequest.
## Returns nothing.
func favourite(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("msg.favourite", request, options, _Models.ConversationMessageRequest)


## `msg.unfavourite`. Always succeeds. Takes ImModels.ConversationMessageRequest. Returns nothing.
func unfavourite(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("msg.unfavourite", request, options, _Models.ConversationMessageRequest)


## `msg.favourites`. Newest first. Page until `nextCursor` is missing: a page can be short with more behind
## it. Takes ImModels.PageRequest, or nothing. Returns ImModels.PagedResult of ImModels.ImMessage.
func favourites(request: Dictionary = {}, options: _Options = null) -> _Result:
	return await _call("msg.favourites", request, options, _Models.PageRequest)


## `msg.burn`. Starts the countdown of a message sent with `options.expireIn`. Call it when the message is
## shown. Takes ImModels.ConversationMessageRequest. Returns nothing.
func burn(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("msg.burn", request, options, _Models.ConversationMessageRequest)


## `msg.search`. Newest first. 1203 while search is off, 1204 when the plan does not include it, 1003 over
## the rate limit. Takes ImModels.SearchMessagesRequest. Returns ImModels.PagedResult of ImModels.ImMessage.
func search(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("msg.search", request, options, _Models.SearchMessagesRequest)


## `msg.receiptDetail`. Who has read one message. 1410 when it was not sent with `options.needReceipt`.
## Takes ImModels.ReceiptDetailRequest. Returns ImModels.MessageReceipt.
func receipt_detail(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("msg.receiptDetail", request, options, _Models.ReceiptDetailRequest)


## `msg.streamBegin`. Opens a stream; ImStreamWriter wraps the four calls. `clientMsgId` is required and not
## filled in. Takes ImModels.BeginStreamRequest. Returns ImModels.StreamHandle.
func stream_begin(request: Dictionary, options: _Options = null) -> _Result:
	var result := await _call("msg.streamBegin", request, options, _Models.BeginStreamRequest)
	if result.ok and result.data is Dictionary:
		_repair(result.data, ["startedAt", "idleTimeoutSeconds"], [])
	return result


## `msg.streamAppend`. Await each fragment before the next: the server numbers them in the order they
## arrive. Takes ImModels.StreamAppendRequest. Returns nothing.
func stream_append(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("msg.streamAppend", request, options, _Models.StreamAppendRequest)


## `msg.streamComplete`. Turns the stream into one ordinary message, which also arrives through
## ImClient.message_received, so nothing is recorded against a cursor here. Takes
## ImModels.CompleteStreamRequest. Returns ImModels.SendMessageResult.
func stream_complete(request: Dictionary, options: _Options = null) -> _Result:
	var result := await _call("msg.streamComplete", request, options, _Models.CompleteStreamRequest)
	if result.ok and result.data is Dictionary:
		_repair(result.data, ["seq", "createTime"], ["messageId"])
	return result


## `msg.streamAbort`. Ends the stream with no message. Takes ImModels.StreamAbortRequest. Returns nothing.
func stream_abort(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("msg.streamAbort", request, options, _Models.StreamAbortRequest)


## `msg.schedule`. Not idempotent: after a lost reply look in msg.scheduled before trying again. Nothing is
## filled in. Takes ImModels.ScheduleRequest. Returns ImModels.ScheduledMessage.
func schedule(request: Dictionary, options: _Options = null) -> _Result:
	var result := await _call("msg.schedule", request, options, _Models.ScheduleRequest)
	if result.ok and result.data is Dictionary:
		_repair_scheduled(result.data)
	return result


## `msg.scheduled`. This user's scheduled messages, earliest first, with those settled in the last 48 hours
## or so. Sent when `messageId` is there, failed or cancelled when `error` is. Takes ImModels.PageRequest,
## or nothing. Returns ImModels.PagedResult of ImModels.ScheduledMessage.
func scheduled(request: Dictionary = {}, options: _Options = null) -> _Result:
	var result := await _call("msg.scheduled", request, options, _Models.PageRequest)
	for entry: Dictionary in _list(result, "items"):
		_repair_scheduled(entry)
	return result


## `msg.cancelScheduled`. 1006 when it can no longer be cancelled. Takes ImModels.ScheduleIdRequest. Returns
## nothing.
func cancel_scheduled(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("msg.cancelScheduled", request, options, _Models.ScheduleIdRequest)


## `msg.translate`. A message that could not be translated has `error` in its item while the call succeeds.
## Takes ImModels.TranslateRequest. Returns ImModels.TranslationResult.
func translate(request: Dictionary, options: _Options = null) -> _Result:
	var result := await _call("msg.translate", request, options, _Models.TranslateRequest)
	for item: Dictionary in _list(result, "items"):
		_repair(item, [], ["messageId"])
	return result


static func _repair_scheduled(entry: Dictionary) -> void:
	_repair(entry, ["sendAt", "createdAt"], [])
	# Being there is what says it was sent.
	if entry.get("messageId") == null:
		entry.erase("messageId")
	else:
		entry.messageId = _Json.as_id(entry.messageId)

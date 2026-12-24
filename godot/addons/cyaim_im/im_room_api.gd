class_name ImRoomApi
extends "im_api.gd"
## Chat rooms. Their messages are never stored: they have `seq` 0 and touch no cursor.
##
## Reached as `ImClient.room`.


## `room.join`. Enters on this connection. `recent` is oldest first and is not raised through
## message_received. After a reconnect, join again. Takes ImModels.RoomIdRequest. Returns
## ImModels.RoomJoinResult.
func join(request: Dictionary, options: _Options = null) -> _Result:
	var result := await _call("room.join", request, options, _Models.RoomIdRequest)
	if result.ok and result.data is Dictionary:
		_repair(result.data, ["onlineCount"], [])
		if result.data.get("room") is Dictionary:
			_repair(result.data.room, ["maxOnline", "createdAt"], [])
	for message: Dictionary in _list(result, "recent"):
		_repair(message, ["seq", "sendTime", "createTime"], ["messageId"])
	return result


## `room.quit`. Leaves on this connection. Takes ImModels.RoomIdRequest. Returns nothing.
func quit(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("room.quit", request, options, _Models.RoomIdRequest)


## `room.send`. Fills in the same three fields of `message` as msg.send. The `seq` returned is 0 and no
## cursor moves. Takes ImModels.RoomSendRequest. Returns ImModels.SendMessageResult.
func send(request: Dictionary, options: _Options = null) -> _Result:
	var body := request
	if request.get("message") is Dictionary:
		body = request.duplicate()
		body.message = _fill_in(request.message)
	var result := await _call("room.send", body, options, _Models.RoomSendRequest)
	if result.ok and result.data is Dictionary:
		_repair(result.data, ["seq", "createTime"], ["messageId"])
	return result


## `room.onlineCount`. Connections in the room, across the cluster. Takes ImModels.RoomIdRequest. Returns
## int.
func online_count(request: Dictionary, options: _Options = null) -> _Result:
	var result := await _call("room.onlineCount", request, options, _Models.RoomIdRequest)
	if result.ok:
		result.data = _Json.as_long(result.data)
	return result


## `room.memberList`. A sample of the user ids in the room, not all of them. Takes
## ImModels.RoomCursorRequest. Returns ImModels.PagedResult of String.
func member_list(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("room.memberList", request, options, _Models.RoomCursorRequest)


## `room.mute`. Without `userId`, the whole room. Without `untilMs`, or with one in the past, it unmutes.
## Takes ImModels.RoomMuteRequest. Returns nothing.
func mute(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("room.mute", request, options, _Models.RoomMuteRequest)


## `room.kick`. Removes a member. Takes ImModels.RoomKickRequest. Returns nothing.
func kick(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("room.kick", request, options, _Models.RoomKickRequest)

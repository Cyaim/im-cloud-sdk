class_name ImFriendApi
extends "im_api.gd"
## Contacts and blocking. Reached as `ImClient.friend`.


## `friend.list`. Contacts. Takes ImModels.CursorRequest, or nothing. Returns ImModels.PagedResult of
## ImModels.Friend.
func list(request: Dictionary = {}, options: _Options = null) -> _Result:
	return await _call("friend.list", request, options, _Models.CursorRequest)


## `friend.add`. Sends a request, or adds at once if the application needs no approval. Takes
## ImModels.AddFriendRequest. Returns nothing.
func add(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("friend.add", request, options, _Models.AddFriendRequest)


## `friend.handleRequest`. Answers a request. Takes ImModels.HandleFriendRequest. Returns nothing.
func handle_request(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("friend.handleRequest", request, options, _Models.HandleFriendRequest)


## `friend.requestList`. Requests received, or those sent when `incoming` is false. Takes
## ImModels.FriendRequestListRequest, or nothing. Returns ImModels.PagedResult of ImModels.FriendRequest.
func request_list(request: Dictionary = {}, options: _Options = null) -> _Result:
	return await _call("friend.requestList", request, options, _Models.FriendRequestListRequest)


## `friend.delete`. Removes a contact. Takes ImModels.UserIdRequest. Returns nothing.
func delete(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("friend.delete", request, options, _Models.UserIdRequest)


## `friend.blockList`. Users blocked by this one. Takes ImModels.CursorRequest, or nothing. Returns
## ImModels.PagedResult of ImModels.BlockEntry.
func block_list(request: Dictionary = {}, options: _Options = null) -> _Result:
	return await _call("friend.blockList", request, options, _Models.CursorRequest)


## `friend.block`. App stores require an application with user content to offer this. Takes
## ImModels.BlockRequest. Returns nothing.
func block(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("friend.block", request, options, _Models.BlockRequest)


## `friend.unblock`. Lifts a block. Takes ImModels.UserIdRequest. Returns nothing.
func unblock(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("friend.unblock", request, options, _Models.UserIdRequest)


## `friend.setRemark`. Leaving out `remark` clears it; leaving out `tags` keeps them. Takes
## ImModels.SetRemarkRequest. Returns nothing.
func set_remark(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("friend.setRemark", request, options, _Models.SetRemarkRequest)

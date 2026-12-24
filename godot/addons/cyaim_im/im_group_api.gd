class_name ImGroupApi
extends "im_api.gd"
## Groups. Reached as `ImClient.group`.


## `group.create`. The caller becomes the owner. Takes ImModels.CreateGroupRequest. Returns ImModels.Group.
func create(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("group.create", request, options, _Models.CreateGroupRequest)


## `group.info`. One group. Takes ImModels.GroupIdRequest. Returns ImModels.Group.
func info(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("group.info", request, options, _Models.GroupIdRequest)


## `group.update`. `update` holds the fields to change. Takes ImModels.UpdateGroupCommand. Returns nothing.
func update(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("group.update", request, options, _Models.UpdateGroupCommand)


## `group.dismiss`. Owner only. Cannot be undone. Takes ImModels.GroupIdRequest. Returns nothing.
func dismiss(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("group.dismiss", request, options, _Models.GroupIdRequest)


## `group.memberList`. Members, by page. Takes ImModels.GroupCursorRequest. Returns ImModels.PagedResult of
## ImModels.GroupMember.
func member_list(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("group.memberList", request, options, _Models.GroupCursorRequest)


## `group.joined`. The groups this user is in. Takes ImModels.CursorRequest, or nothing. Returns
## ImModels.PagedResult of ImModels.Group.
func joined(request: Dictionary = {}, options: _Options = null) -> _Result:
	return await _call("group.joined", request, options, _Models.CursorRequest)


## `group.invite`. Adds members. Takes ImModels.GroupMembersRequest. Returns nothing.
func invite(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("group.invite", request, options, _Models.GroupMembersRequest)


## `group.kick`. Removes members. Takes ImModels.GroupMembersRequest. Returns nothing.
func kick(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("group.kick", request, options, _Models.GroupMembersRequest)


## `group.quit`. Leaves the group. Takes ImModels.GroupIdRequest. Returns nothing.
func quit(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("group.quit", request, options, _Models.GroupIdRequest)


## `group.join`. 1508 means the request was filed and waits for approval. Takes ImModels.JoinGroupRequest.
## Returns nothing.
func join(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("group.join", request, options, _Models.JoinGroupRequest)


## `group.transfer`. Owner only. The old owner becomes a plain member. Takes ImModels.TransferOwnerRequest.
## Returns nothing.
func transfer(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("group.transfer", request, options, _Models.TransferOwnerRequest)


## `group.applicationList`. Requests to join, in every status. An empty `groupId` lists all groups this user
## manages. Takes ImModels.GroupCursorRequest, or nothing. Returns ImModels.PagedResult of
## ImModels.GroupApplication.
func application_list(request: Dictionary = {}, options: _Options = null) -> _Result:
	return await _call("group.applicationList", {"groupId": ""} if request.is_empty() else request, options,
			_Models.GroupCursorRequest)


## `group.handleApplication`. Answers a request to join. Takes ImModels.HandleApplicationRequest. Returns
## nothing.
func handle_application(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("group.handleApplication", request, options, _Models.HandleApplicationRequest)


## `group.setRole`. Owner only. `role` is Member or Admin and nothing else: the server stores any other
## number as it is. Ownership moves with transfer(). Takes ImModels.SetRoleRequest. Returns nothing.
func set_role(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("group.setRole", request, options, _Models.SetRoleRequest)


## `group.mute`. The whole group. Leaving out `mute` mutes; an `untilMs` in the past means no end. Takes
## ImModels.MuteGroupRequest. Returns nothing.
func mute(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("group.mute", request, options, _Models.MuteGroupRequest)


## `group.muteMember`. One member. Without `untilMs`, or with one in the past, it unmutes. Takes
## ImModels.MuteMemberRequest. Returns nothing.
func mute_member(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("group.muteMember", request, options, _Models.MuteMemberRequest)


## `group.setNickname`. A nickname inside the group: the caller's own without `userId`. Takes
## ImModels.SetGroupNicknameRequest. Returns nothing.
func set_nickname(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("group.setNickname", request, options, _Models.SetGroupNicknameRequest)


## `group.announcement`. Leaving out `announcement` clears it. Takes ImModels.AnnouncementRequest. Returns
## nothing.
func announcement(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("group.announcement", request, options, _Models.AnnouncementRequest)

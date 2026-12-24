class_name ImConvApi
extends "im_api.gd"
## Conversations: the list, read positions, settings, folders. Reached as `ImClient.conv`.


## `conv.list`. Pass the largest `updatedAt` you hold as `updatedAfter` to get only what changed. Takes
## ImModels.ListConversationsRequest, or nothing. Returns ImModels.PagedResult of ImModels.ConversationView.
func list(request: Dictionary = {}, options: _Options = null) -> _Result:
	return await _call("conv.list", request, options, _Models.ListConversationsRequest)


## `conv.get`. Not called `get`, which every Godot object already has. Takes ImModels.ConversationIdRequest.
## Returns ImModels.ConversationView.
func get_conversation(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("conv.get", request, options, _Models.ConversationIdRequest)


## `conv.read`. Moves the read position on every device of this user. Takes ImModels.ReadRequest. Returns
## nothing.
func read(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("conv.read", request, options, _Models.ReadRequest)


## `conv.setting`. Changes only the settings given. Takes ImModels.UpdateConversationSettingRequest. Returns
## nothing.
func setting(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("conv.setting", request, options, _Models.UpdateConversationSettingRequest)


## `conv.delete`. Removes the conversation from this user's list only. Takes ImModels.ConversationIdRequest.
## Returns nothing.
func delete(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("conv.delete", request, options, _Models.ConversationIdRequest)


## `conv.clear`. Clears this user's view of the history only. Takes ImModels.ConversationIdRequest. Returns
## nothing.
func clear(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("conv.clear", request, options, _Models.ConversationIdRequest)


## `conv.unreadTotal`. The number for the application's badge. Returns int.
func unread_total(options: _Options = null) -> _Result:
	var result := await _call("conv.unreadTotal", {}, options)
	if result.ok:
		result.data = _Json.as_long(result.data)
	return result


## `conv.markUnread`. Leaving out `unread` marks it; `unread` false takes the mark off. Takes
## ImModels.MarkUnreadRequest. Returns nothing.
func mark_unread(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("conv.markUnread", request, options, _Models.MarkUnreadRequest)


## `conv.folders`. An array, not a page. Returns Array[ImModels.ConversationFolder].
func folders(options: _Options = null) -> _Result:
	return await _call("conv.folders", {}, options)


## `conv.upsertFolder`. Creates, or replaces when `folderId` is given. What a replacement leaves out is
## reset. Takes ImModels.UpsertFolderRequest. Returns ImModels.ConversationFolder.
func upsert_folder(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("conv.upsertFolder", request, options, _Models.UpsertFolderRequest)


## `conv.deleteFolder`. The conversations in it stay. Takes ImModels.FolderIdRequest. Returns nothing.
func delete_folder(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("conv.deleteFolder", request, options, _Models.FolderIdRequest)

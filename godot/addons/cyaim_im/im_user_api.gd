class_name ImUserApi
extends "im_api.gd"
## Profiles and presence. Reached as `ImClient.user`.


## `user.me`. This user's profile. Returns ImModels.UserProfile.
func me(options: _Options = null) -> _Result:
	return await _call("user.me", {}, options)


## `user.profile`. One profile. Takes ImModels.UserIdRequest. Returns ImModels.UserProfile.
func profile(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("user.profile", request, options, _Models.UserIdRequest)


## `user.batchProfile`. Up to 200 profiles in one call. Takes ImModels.UserIdsRequest. Returns
## Array[ImModels.UserProfile].
func batch_profile(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("user.batchProfile", request, options, _Models.UserIdsRequest)


## `user.updateProfile`. `patch` holds the fields to change. Takes ImModels.UpdateProfileRequest. Returns
## nothing.
func update_profile(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("user.updateProfile", request, options, _Models.UpdateProfileRequest)


## `user.presence`. 1203 when the application has presence off. Takes ImModels.UserIdsRequest. Returns
## Array[ImModels.PresenceState].
func presence(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("user.presence", request, options, _Models.UserIdsRequest)


## `user.subscribePresence`. Changes arrive through ImClient.on_presence. Lapses after `ttlSeconds`;
## subscribe again before that. Takes ImModels.SubscribePresenceRequest. Returns nothing.
func subscribe_presence(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("user.subscribePresence", request, options, _Models.SubscribePresenceRequest)


## `user.unsubscribePresence`. Ends subscribe_presence for these users. Takes ImModels.UserIdsRequest.
## Returns nothing.
func unsubscribe_presence(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("user.unsubscribePresence", request, options, _Models.UserIdsRequest)


## `user.setStatus`. Expires after seven days. An empty request clears it. Takes ImModels.SetStatusRequest.
## Returns nothing.
func set_status(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("user.setStatus", request, options, _Models.SetStatusRequest)

class_name ImConnApi
extends "im_api.gd"
## The session. The SDK makes all three calls itself; an application needs reauth() at most.
##
## Reached as `ImClient.conn`.


## `conn.heartbeat`. Beats on the interval the server returned. Returns ImModels.HeartbeatResult.
func heartbeat(options: _Options = null) -> _Result:
	return await _call("conn.heartbeat", {}, options)


## `conn.reauth`. Swaps the token on the open socket, for the connections after it too. Call it before the
## current token expires: an expired one cannot open a connection. Takes ImModels.ReauthRequest. Returns nothing.
func reauth(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("conn.reauth", request, options, _Models.ReauthRequest)


## `conn.sync`. Calling it by hand moves no cursor and repairs nothing. Takes ImModels.ResumeRequest.
## Returns ImModels.ResumeResult.
func sync(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("conn.sync", request, options, _Models.ResumeRequest)

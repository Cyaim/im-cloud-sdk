class_name ImPushApi
extends "im_api.gd"
## Offline push. Reached as `ImClient.push`.
##
## The application obtains the vendor token; pass it to set_token() at startup and whenever it changes,
## and the SDK registers it on every connect.

var _is_connected: Callable
## `func(text)`: a debug line in the SDK's log.
var _note: Callable
var _provider := ""
var _token := ""
var _registered := false
## Goes up with every token given or cleared. Only the answer about the newest one counts.
var _serial := 0


func _init(start: Callable, is_connected_now: Callable, note: Callable) -> void:
	super(start)
	_is_connected = is_connected_now
	_note = note


## Whether the server has confirmed the current token.
func is_registered() -> bool:
	return _registered


func get_current_token() -> String:
	return _token


## `push.register`. Registers the push token of this device. set_token() calls it at the right moments.
## The token is remembered even when this fails, and tried again on the next connect. Takes
## ImModels.RegisterPushTokenRequest. Returns nothing.
func register(request: Dictionary, options: _Options = null) -> _Result:
	_hold(request.get("provider", ""), request.get("token", ""))
	var serial := _serial
	var result := await _call("push.register", request, options, _Models.RegisterPushTokenRequest)
	if serial == _serial:
		_registered = result.ok
	return result


## `push.unregister`. Must come before disconnecting. ImClient.logout() does both in order. Returns
## nothing.
func unregister(options: _Options = null) -> _Result:
	var serial := _serial
	var result := await _call("push.unregister", {}, options)
	if result.ok and serial == _serial:
		_registered = false
	return result


## `push.clicked`. The user tapped a notification. Call it from the tap handler with what the
## notification carried. Statistics only, so a failure is reported as success, with a line in ImClient.log; only
## cancelling shows.
## Takes ImModels.PushClickedRequest, or nothing. Returns nothing.
func clicked(request: Dictionary = {}, options: _Options = null) -> _Result:
	var result := await _call("push.clicked", request, options, _Models.PushClickedRequest)
	if result.ok or result.cancelled:
		return result
	if _note.is_valid():
		_note.call("push.clicked was not recorded: %s" % result.error)
	return _Result.success()


## Coroutine. Remembers the vendor token, and registers it now when connected or else on the next
## connect. `provider` is "apns", "fcm", "huawei", "xiaomi", "oppo", "vivo" or "honor".
func set_token(provider: String, token: String) -> _Result:
	_hold(provider, token)
	if token.is_empty() or not (_is_connected.is_valid() and _is_connected.call()):
		return _Result.success()
	return await register({"provider": provider, "token": token})


## Forgets the token without telling the server.
func clear_token() -> void:
	_hold("", "")


## Internal. False when a token is held and the server did not take it.
func register_on_connect() -> bool:
	if _token.is_empty():
		return true
	return (await register({"provider": _provider, "token": _token})).ok


func _hold(provider: String, token: String) -> void:
	_serial += 1
	if provider != _provider or token != _token:
		_registered = false
	_provider = provider
	_token = token

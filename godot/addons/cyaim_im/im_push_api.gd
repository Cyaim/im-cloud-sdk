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
## Takes ImModels.RegisterPushTokenRequest. Returns nothing.
func register(request: Dictionary, options: _Options = null) -> _Result:
	var held := [_provider, _token]
	var result := await _call("push.register", request, options, _Models.RegisterPushTokenRequest)
	# Replaced or forgotten while the server was answering: this answer is not about the current token.
	if result.ok and held == [_provider, _token]:
		_provider = request.get("provider", "")
		_token = request.get("token", "")
		_registered = true
	return result


## `push.unregister`. Must come before disconnecting. ImClient.logout() does both in order. Returns
## nothing.
func unregister(options: _Options = null) -> _Result:
	var result := await _call("push.unregister", {}, options)
	if result.ok:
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
	if provider != _provider or token != _token:
		_registered = false
	_provider = provider
	_token = token
	if token.is_empty() or not (_is_connected.is_valid() and _is_connected.call()):
		return _Result.success()
	return await register({"provider": provider, "token": token})


## Forgets the token without telling the server.
func clear_token() -> void:
	_provider = ""
	_token = ""
	_registered = false


## Internal. False when a token is held and the server did not take it.
func register_on_connect() -> bool:
	if _token.is_empty():
		return true
	var held := [_provider, _token]
	var result := await register({"provider": _provider, "token": _token})
	if not result.ok and held == [_provider, _token]:
		_registered = false
	return result.ok

class_name ImKeysApi
extends "im_api.gd"
## The key directory for end-to-end encryption. The SDK carries keys and does no cryptography.
##
## Reached as `ImClient.keys`.


## `keys.publish`. The connected device's public keys. Replaces everything but the one-time keys, which are
## added to. Takes ImModels.PublishKeysRequest. Returns nothing.
func publish(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("keys.publish", request, options, _Models.PublishKeysRequest)


## `keys.upload`. More one-time keys for this device. The server holds at most 100. Takes
## ImModels.UploadOneTimeKeysRequest. Returns nothing.
func upload(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("keys.upload", request, options, _Models.UploadOneTimeKeysRequest)


## `keys.remaining`. One-time keys left on this device, or on another one of this user's. Takes
## ImModels.RemainingKeysRequest, or nothing. Returns int.
func remaining(request: Dictionary = {}, options: _Options = null) -> _Result:
	var result := await _call("keys.remaining", request, options, _Models.RemainingKeysRequest)
	if result.ok:
		result.data = _Json.as_long(result.data)
	return result


## `keys.claim`. Uses up one of the other device's one-time keys: do not repeat it blindly or call it in
## advance. Takes ImModels.ClaimBundleRequest. Returns ImModels.PreKeyBundle.
func claim(request: Dictionary, options: _Options = null) -> _Result:
	var result := await _call("keys.claim", request, options, _Models.ClaimBundleRequest)
	if result.ok and result.data is Dictionary:
		if result.data.get("signedPreKey") is Dictionary:
			_repair(result.data.signedPreKey, ["createdAt"], [])
		if result.data.get("oneTimePreKey") == null:
			result.data.erase("oneTimePreKey")
	return result


## `keys.devices`. The devices a user has published keys for; without `userId`, this user's own. An array.
## Takes ImModels.DeviceKeysRequest, or nothing. Returns Array[ImModels.DeviceKeyInfo].
func devices(request: Dictionary = {}, options: _Options = null) -> _Result:
	var result := await _call("keys.devices", request, options, _Models.DeviceKeysRequest)
	if result.ok:
		var devices: Array = result.data if result.data is Array else []
		result.data = devices.filter(func(device: Variant) -> bool: return device is Dictionary)
		for device: Dictionary in result.data:
			_repair(device, ["publishedAt", "remainingOneTimeKeys"], [])
	return result


## `keys.revoke`. Forgets one of this user's devices. Takes ImModels.RevokeDeviceRequest. Returns nothing.
func revoke(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("keys.revoke", request, options, _Models.RevokeDeviceRequest)


## `keys.safetyNumber`. Twelve groups of five digits, the same on both sides. Takes
## ImModels.SafetyNumberRequest. Returns String.
func safety_number(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("keys.safetyNumber", request, options, _Models.SafetyNumberRequest)

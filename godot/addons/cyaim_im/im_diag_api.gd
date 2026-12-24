class_name ImDiagApi
extends "im_api.gd"
## Device log requests. The SDK answers them itself. Reached as `ImClient.diag`.


## `diag.logRequests`. Open requests for this device's log. Returns Array[ImModels.PendingDeviceLog].
func log_requests(options: _Options = null) -> _Result:
	return await _call("diag.logRequests", {}, options)


## `diag.logUploaded`. Reports the outcome of a request. Takes ImModels.DeviceLogAnswer. Returns nothing.
func log_uploaded(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("diag.logUploaded", request, options, _Models.DeviceLogAnswer)

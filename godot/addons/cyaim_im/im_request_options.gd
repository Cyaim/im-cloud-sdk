class_name ImRequestOptions
extends RefCounted
## Per-call options.

const _CancelToken := preload("im_cancel_token.gd")

var cancel_token: _CancelToken = null

## Overrides ImConnectionOptions.request_timeout_ms for this call. 0 keeps the default.
var timeout_ms := 0

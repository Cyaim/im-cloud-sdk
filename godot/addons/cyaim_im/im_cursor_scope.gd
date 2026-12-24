class_name ImCursorScope
extends RefCounted
## Internal. Whose cursors these are: server host, application and user (CONTRACT §5.3). Not the device,
## since a store is already local to one.

const _DEFAULT_PORTS := {"wss": ":443", "https": ":443", "ws": ":80", "http": ":80"}


## Stamped into every snapshot and compared on load, so that a store shared by two accounts cannot hand
## one of them the other's position. Spelled the same in every SDK.
static func key(endpoint: String, app_id: String, user_id: String) -> String:
	return "%s|%s|%s" % [_host(endpoint), app_id, user_id if user_id else "*"]


## The hash keeps apart keys that differ only in characters a file name cannot hold, or only in case.
static func file_name(scope_key: String) -> String:
	var readable := RegEx.create_from_string("[^A-Za-z0-9._-]+").sub(scope_key, "_", true)
	return "%s-%s" % [readable.left(80), scope_key.sha256_text().left(12)]


static func _host(endpoint: String) -> String:
	var scheme_end := endpoint.find("://")
	if scheme_end < 0:
		return endpoint
	var rest := endpoint.substr(scheme_end + 3)
	for separator: String in ["/", "?", "#"]:
		rest = rest.get_slice(separator, 0)
	rest = rest.get_slice("@", rest.get_slice_count("@") - 1).to_lower()
	return rest.trim_suffix(_DEFAULT_PORTS.get(endpoint.left(scheme_end).to_lower(), ""))

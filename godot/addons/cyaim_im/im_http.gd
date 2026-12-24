extends RefCounted
## Internal. HTTP uploads to the addresses the server hands out.

const TIMEOUT_SECONDS := 60.0


## Coroutine. The status of the answer, or 0 when there was none. `host` must be in the scene tree.
static func send(host: Node, url: String, headers: PackedStringArray, method: HTTPClient.Method,
		body: PackedByteArray) -> int:
	if not host.is_inside_tree():
		return 0
	var http := HTTPRequest.new()
	http.timeout = TIMEOUT_SECONDS
	http.process_mode = Node.PROCESS_MODE_ALWAYS
	host.add_child(http)
	var status := 0
	if http.request_raw(url, headers, method, body) == OK:
		var answer: Array = await http.request_completed
		status = answer[1] if answer[0] == HTTPRequest.RESULT_SUCCESS else 0
	http.queue_free()
	return status


## multipart/form-data: the fields first and the file last, as object storage requires. Returns
## `[headers, body]`.
static func form(fields: Dictionary, file: PackedByteArray, content_type: String) -> Array:
	var boundary := "im-%s" % Crypto.new().generate_random_bytes(16).hex_encode()
	var head := ""
	for key: String in fields:
		head += "--%s\r\nContent-Disposition: form-data; name=\"%s\"\r\n\r\n%s\r\n" % [
				boundary, key, fields[key]]
	head += "--%s\r\nContent-Disposition: form-data; name=\"file\"; filename=\"blob\"\r\n" % boundary
	head += "Content-Type: %s\r\n\r\n" % content_type
	var body := head.to_utf8_buffer()
	body.append_array(file)
	body.append_array(("\r\n--%s--\r\n" % boundary).to_utf8_buffer())
	return [PackedStringArray(["Content-Type: multipart/form-data; boundary=" + boundary]), body]

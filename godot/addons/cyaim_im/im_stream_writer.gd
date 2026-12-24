class_name ImStreamWriter
extends RefCounted
## The sending side of a streamed reply.
##
## [codeblock]
## var writer := ImStreamWriter.new(im.msg)
## var begun := await writer.begin({"receiverId": "bob", "clientMsgId": my_id})
## if begun.ok:
##     for piece in pieces:
##         await writer.append(piece)
##     await writer.complete()
## [/codeblock]

const _MsgApi := preload("im_msg_api.gd")
const _Options := preload("im_request_options.gd")
const _Result := preload("im_result.gd")

## What `msg.streamBegin` answered, ImModels.StreamHandle. Empty until begin() succeeds.
var handle := {}

var _msg: _MsgApi


## Pass a `handle` to go on with a stream that is already open.
func _init(msg: _MsgApi, open_handle := {}) -> void:
	_msg = msg
	handle = open_handle


func get_stream_id() -> String:
	return handle.get("streamId", "")


## Opens the stream. Takes ImModels.BeginStreamRequest.
func begin(request: Dictionary, options: _Options = null) -> _Result:
	var result := await _msg.stream_begin(request, options)
	if result.ok and result.data is Dictionary:
		handle = result.data
	return result


func append(delta: String, options: _Options = null) -> _Result:
	return await _msg.stream_append({"streamId": get_stream_id(), "delta": delta}, options)


## Turns the stream into a message made of the pieces, or of `content` when `request` has it. Returns
## ImModels.SendMessageResult.
func complete(request := {}, options: _Options = null) -> _Result:
	return await _msg.stream_complete({"streamId": get_stream_id()}.merged(request), options)


## Ends the stream without a message.
func abort(reason := "", options: _Options = null) -> _Result:
	var request := {"streamId": get_stream_id()}
	if not reason.is_empty():
		request.reason = reason
	return await _msg.stream_abort(request, options)

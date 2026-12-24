extends "test_case.gd"
## A connection on a fake clock and fake sockets. Nothing moves until the test calls step().

const ImConnection := preload("res://addons/cyaim_im/im_connection.gd")
const ImClientOptions := preload("res://addons/cyaim_im/im_client_options.gd")
const ImClient := preload("res://addons/cyaim_im/im_client.gd")
const ImCall := preload("res://addons/cyaim_im/im_call.gd")
const ImCancelToken := preload("res://addons/cyaim_im/im_cancel_token.gd")
const ImError := preload("res://addons/cyaim_im/im_error.gd")
const ImErrorCode := preload("res://addons/cyaim_im/im_error_code.gd")
const ImPushTarget := preload("res://addons/cyaim_im/im_push_target.gd")
const ImRequestOptions := preload("res://addons/cyaim_im/im_request_options.gd")
const ImSdk := preload("res://addons/cyaim_im/im_sdk.gd")
const FakeClock := preload("fake_clock.gd")
const FakeCursorStore := preload("fake_cursor_store.gd")
const FakeTransport := preload("fake_transport.gd")

const State := ImConnection.State

var clock := FakeClock.new()
var sockets: Array[FakeTransport] = []
## What the next sockets answer to connect_to().
var connect_error := OK

## Whatever the test polls: an ImConnection or an ImClient.
var _subject: Object = null


func after_each() -> void:
	if _subject is Node:
		_subject.free()
	elif _subject != null:
		_subject.close()
		# A test's lambdas often capture the connection they listen to, and would keep it alive.
		_subject._listeners.clear()
		for connected: Dictionary in _subject.state_changed.get_connections():
			_subject.state_changed.disconnect(connected.callable)


func options() -> ImClientOptions:
	var made := ImClientOptions.new()
	made.endpoint = "wss://im.test"
	made.app_id = "demo"
	made.user_id = "alice"
	made.token = "token-1"
	made.device_id = "device-1"
	made.platform = 5
	made.request_timeout_ms = 200
	made.cursor_store = FakeCursorStore.new()
	# Write through: the debounce has tests of its own.
	made.cursor_flush_interval_ms = 0
	made.clock = clock.read
	# Zero jitter: the distribution is tested in test_backoff.gd.
	made.random = func() -> float: return 0.0
	made.transport_factory = _make_socket
	return made


func _make_socket() -> FakeTransport:
	var socket := FakeTransport.new()
	socket.connect_error = connect_error
	sockets.append(socket)
	return socket


## The latest socket.
func socket() -> FakeTransport:
	return sockets.back()


func new_connection(with: ImClientOptions = options()) -> ImConnection:
	_subject = ImConnection.new(with)
	return _subject


func open_connection(with: ImClientOptions = options()) -> ImConnection:
	var connection := new_connection(with)
	connection.open()
	accept()
	return connection


func new_client(with: ImClientOptions = options()) -> ImClient:
	_subject = ImClient.new(with)
	return _subject


func open_client(with: ImClientOptions = options()) -> ImClient:
	var client := new_client(with)
	client.connect_to_server()
	accept()
	return client


func accept() -> void:
	socket().accept()
	step()


## Moves the clock and polls once.
func step(ms := 0) -> void:
	clock.now += ms
	_subject.poll()


func check_error(call: ImCall, code: int, what := "") -> void:
	check(call.is_done(), what + " did not settle")
	if call.is_done():
		check(not call.result.ok, what + " succeeded")
		check_eq(call.result.error.code if call.result.error else null, code, what)

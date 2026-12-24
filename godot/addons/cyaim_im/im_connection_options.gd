class_name ImConnectionOptions
extends RefCounted

const _Platform := preload("im_platform.gd")

## Base URL, e.g. wss://im.example.com. The channel path is appended.
var endpoint := ""
var channel := "/im"
var app_id := ""
## User token issued by your own backend. Never an app secret.
var token := ""
var device_id := ""
var platform: int = _Platform.current()
## Your application's version. Empty reports the SDK's own.
var client_version := ""
var language := ""

## Milliseconds before an unanswered request fails with 1004.
var request_timeout_ms := 15000

## Milliseconds one connection attempt may take before it counts as failed and is retried. Browsers
## have such a limit built in and WebSocketPeer does not. 0 disables it.
var connect_timeout_ms := 30000

## The longest frame that can be received or sent. WebSocketPeer's own default is 64 KiB, less than one
## full page of synchronised messages.
var inbound_buffer_bytes := 4 * 1024 * 1024
var outbound_buffer_bytes := 1024 * 1024

## `func() -> String`, may be a coroutine. Supply a fresh token when the current one expires; return
## "" to give up. Called when the server closes the socket over an expired token, and when a live
## request is answered 1101, which is repaired on the open socket without a reconnect.
##
## Not called when a token expired while there was no connection: the server then refuses the handshake, and a
## WebSocket client is not told why. See the README.
##
## It has request_timeout_ms to answer, after which the answer counts as "". Give it a function of an
## object that outlives the scene: a coroutine of a freed node never returns.
var on_token_expired := Callable()

## Replaces the transport: `func() -> ImTransport`, called once per connection attempt.
var transport_factory := Callable()

## Milliseconds, monotonic: `func() -> int`. For tests.
var clock := Callable()

## Reconnect jitter, uniform in 0..1: `func() -> float`. For tests.
var random := Callable()

class_name ImClientOptions
extends "im_connection_options.gd"

const _CursorStore := preload("im_cursor_store.gd")
const _LogStore := preload("im_log_store.gd")

## The signed-in user. The token already names them, but the SDK does not parse tokens and keeps the
## cursors of each user apart.
var user_id := ""

## Required: where positions survive a restart. There is no default, because without one every message
## that arrives while the application is closed is lost, and where to write is your decision.
## ImFileCursorStore.for_account() is the usual answer.
var cursor_store: _CursorStore = null

## The longest a commit may wait to be written. 0 writes each one at once. Losing a commit costs a
## repeated delivery and nothing else; the writes that matter more never wait.
var cursor_flush_interval_ms := 1000

## Most messages fetched for one conversation after a gap. A wider gap raises
## ImClient.conversation_needs_reload instead.
var max_auto_repair_seq := 500

## Conversations per page when catching up after a connect, 1 to 500.
var sync_page_limit := 200

## Where the SDK keeps its log. In memory by default, so the log of a crash is gone after it.
var log_store: _LogStore = null

## Replaces the HTTP upload of a device log: `func(url: String, headers: PackedStringArray,
## method: HTTPClient.Method, body: PackedByteArray) -> int`, the status or 0 for no answer. May be a
## coroutine.
var http := Callable()

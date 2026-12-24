class_name ImSdk
extends RefCounted
## Version constants. Both numbers belong in a support ticket.

## This package's own version. Keep it equal to plugin.cfg.
const PACKAGE_VERSION := "0.9.0"

## The client contract this build implements, from endpoint-inventory.json (CONTRACT §9.1).
const CONTRACT_VERSION := "1.1"

## Sent as `cv` on the handshake when the application does not set its own client version.
const CLIENT_VERSION := "im-godot/" + PACKAGE_VERSION

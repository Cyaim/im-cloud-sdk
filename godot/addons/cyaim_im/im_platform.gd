class_name ImPlatform
extends RefCounted
## The `platform` handshake value. Open: a number this build does not know is kept as it is.

const Unknown := 0
const iOS := 1
const Android := 2
const Windows := 3
const macOS := 4
const Web := 5
const MiniProgram := 6
const Linux := 7
## Only ever seen on messages the tenant backend sent through the server API.
const Server := 100


## The platform this process runs on.
static func current() -> int:
	match OS.get_name():
		"iOS":
			return iOS
		"Android":
			return Android
		"Windows":
			return Windows
		"macOS":
			return macOS
		"Web":
			return Web
		"Linux", "FreeBSD", "NetBSD", "OpenBSD", "BSD":
			return Linux
	return Unknown

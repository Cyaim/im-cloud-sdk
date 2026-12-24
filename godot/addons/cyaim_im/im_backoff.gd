class_name ImBackoff
extends RefCounted
## Reconnect delay policy: full jitter.
##
## The wait is a uniform draw from the whole of 0..ceiling, not the ceiling and not the ceiling ±10%.
## A gateway restart drops every client on the node at the same instant; anything narrower brings them
## all back together against a service that has only just started. The constants are the same in every
## SDK and must not be tuned per platform.

const BASE_DELAY_MS := 500
const MAX_DELAY_MS := 30000
const DOUBLING_ATTEMPTS := 6

## Same-connection gap-repair retry (CONTRACT §5.10): 1 s doubling to 30 s, ±20 %.
const REPAIR_RETRY_BASE_MS := 1000
const REPAIR_RETRY_MAX_MS := 30000
const REPAIR_RETRY_JITTER := 0.2


## Upper bound of the draw. The first reconnect after a drop is attempt 1.
static func full_jitter_ceiling(attempt: int) -> int:
	return mini(MAX_DELAY_MS, BASE_DELAY_MS * (1 << clampi(attempt, 0, DOUBLING_ATTEMPTS)))


static func full_jitter_delay(attempt: int, random: Callable) -> float:
	return random.call() * full_jitter_ceiling(attempt)


static func repair_retry_base(attempt: int) -> int:
	return mini(REPAIR_RETRY_MAX_MS, REPAIR_RETRY_BASE_MS * (1 << clampi(attempt - 1, 0, 5)))


## Jitter goes around the capped base, so one wait at the ceiling is 24–36 s.
static func repair_retry_delay(attempt: int, random: Callable) -> float:
	return repair_retry_base(attempt) \
			* (1.0 - REPAIR_RETRY_JITTER + 2.0 * REPAIR_RETRY_JITTER * random.call())

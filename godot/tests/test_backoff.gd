extends "support/test_case.gd"
## Ported from typescript/test/backoff.test.ts. The repair-retry schedule is asserted in TypeScript
## inside repair-outcomes.test.ts; its arithmetic is checked here.

const ImBackoff := preload("res://addons/cyaim_im/im_backoff.gd")

var _seed := 42


## A fixed sequence, so a failure is a change in the policy and not a bad draw.
func _random() -> float:
	_seed = (_seed * 1103515245 + 12345) % 2147483648
	return _seed / 2147483648.0


func test_draws_uniformly_from_zero_to_the_ceiling_rather_than_clustering() -> void:
	var attempt := 6
	var ceiling := ImBackoff.full_jitter_ceiling(attempt)
	var buckets := []
	buckets.resize(10)
	buckets.fill(0)
	var draws := 5000
	var total := 0.0
	var outside := 0

	for i in draws:
		var delay := ImBackoff.full_jitter_delay(attempt, _random)
		if delay < 0 or delay > ceiling:
			outside += 1
		total += delay
		buckets[mini(9, floori(delay / ceiling * 10))] += 1

	check_eq(outside, 0, "draws outside 0..ceiling")
	for count: int in buckets:
		check(count > 0, "a decile of the interval was never drawn")
		check(count < draws / 5.0, "draws clustered into one part of the interval")
	check(absf(total / draws / ceiling - 0.5) < 0.05, "the mean is not half the ceiling")


func test_doubles_the_ceiling_per_attempt_and_then_stops_growing() -> void:
	check_eq(ImBackoff.full_jitter_ceiling(0), ImBackoff.BASE_DELAY_MS)
	check_eq(ImBackoff.full_jitter_ceiling(1), ImBackoff.BASE_DELAY_MS * 2)
	check_eq(ImBackoff.full_jitter_ceiling(2), ImBackoff.BASE_DELAY_MS * 4)
	check_eq(ImBackoff.full_jitter_ceiling(6), ImBackoff.MAX_DELAY_MS)
	check_eq(ImBackoff.full_jitter_ceiling(600), ImBackoff.MAX_DELAY_MS)


func test_matches_the_constants_the_other_client_sdks_use() -> void:
	check_eq(ImBackoff.BASE_DELAY_MS, 500)
	check_eq(ImBackoff.MAX_DELAY_MS, 30000)


func test_repair_retry_doubles_from_one_second_and_jitters_around_the_capped_base() -> void:
	var bases := range(1, 8).map(ImBackoff.repair_retry_base)
	check_eq(bases, [1000, 2000, 4000, 8000, 16000, 30000, 30000])
	check(is_equal_approx(ImBackoff.repair_retry_delay(9, func() -> float: return 0.0), 24000.0), "low end")
	check(is_equal_approx(ImBackoff.repair_retry_delay(9, func() -> float: return 1.0), 36000.0), "high end")

extends "support/api_test_case.gd"
## Ported from typescript/test/keys.test.ts: the key directory for end-to-end encryption. One test there, one
## here. Key material must pass through byte for byte, and a claim uses a key up, so it is never sent twice.

# Standard base64 with every character a re-encoder would touch: `+`, `/` and `=`.
const IDENTITY := "BQ+/ra7fXd3Mu8zN3u/wESIzRFVmd4iZqrvM3e7/ABEi"
const SPK_PUBLIC := "q83vASNFZ4mrze8BI0VniavN7wEjRWeJq83vASNFZ4k="
const SPK_SIGNATURE := "c2lnbmF0dXJlLW92ZXItdGhlLWRlY29kZWQtc3BrLWJ5dGVzLW5vdC10aGUta2V5SWQ+/w=="
const OTK_1 := "b3RrLW9uZS1wdWJsaWMta2V5LWJ5dGVzLTMyLWxvbmc+/w=="
const OTK_2 := "b3RrLXR3by1wdWJsaWMta2V5LWJ5dGVzLTMyLWxvbmc+/w=="
const ALGORITHM := "x3dh-ed25519-aes256gcm-v1"

const SIGNED := {"keyId": "spk-7", "publicKey": SPK_PUBLIC, "signature": SPK_SIGNATURE, "createdAt": 1761100000000}
const ONE_TIME := {"keyId": "otk-1", "publicKey": OTK_1}
const ONE_TIME_KEYS := [ONE_TIME, {"keyId": "otk-2", "publicKey": OTK_2}]
const PUBLISH := {"identityKey": IDENTITY, "signedPreKey": SIGNED, "oneTimePreKeys": ONE_TIME_KEYS,
		"algorithm": ALGORITHM}
const UPLOAD := {"keys": ONE_TIME_KEYS}
const CLAIM := {"userId": "bob", "deviceId": "bob-phone"}
const REVOKE := {"deviceId": "old-laptop"}
const SAFETY := {"peerUserId": "bob"}
const BUNDLE := {"userId": "bob", "deviceId": "bob-phone", "identityKey": IDENTITY, "signedPreKey": SIGNED,
		"oneTimePreKey": ONE_TIME, "algorithm": ALGORITHM}
const DEVICE := {"deviceId": "bob-phone", "platform": 2, "identityKey": IDENTITY,
		"publishedAt": 1761100000000, "remainingOneTimeKeys": 42}


# ------------------------------------------------------------------ the frames

func test_publish_carries_every_field_with_the_key_material_untouched() -> void:
	open()
	begin(client.keys.publish, [PUBLISH])
	check_eq(body("keys.publish"), PUBLISH)
	# Nested members are bound case-sensitively: these names exactly, or the call is 1000.
	var text := raw("keys.publish")
	for part: String in [
		'"signedPreKey":{"keyId":"spk-7","publicKey":"%s","signature":"%s","createdAt":1761100000000}' \
				% [SPK_PUBLIC, SPK_SIGNATURE],
		'"oneTimePreKeys":[{"keyId":"otk-1","publicKey":"%s"},{"keyId":"otk-2","publicKey":"%s"}]' % [OTK_1, OTK_2],
		'"identityKey":"%s"' % IDENTITY,
	]:
		check(part in text, "%s is not in %s" % [part, text])


func test_publish_names_no_device_and_no_platform_and_adds_nothing() -> void:
	open()
	var least := {"identityKey": IDENTITY, "signedPreKey": without(SIGNED, ["createdAt"])}
	begin(client.keys.publish, [least])
	check_eq(body("keys.publish"), least)
	check(not ('"deviceId"' in raw("keys.publish") or '"platform"' in raw("keys.publish")), raw("keys.publish"))


func test_upload_carries_its_keys_under_keys() -> void:
	open()
	begin(client.keys.upload, [UPLOAD])
	check_eq(body("keys.upload"), UPLOAD)
	check('"body":{"keys":[{"keyId":"otk-1","publicKey":"%s"},{"keyId":"otk-2","publicKey":"%s"}]}' % [OTK_1, OTK_2]
			in raw("keys.upload"), raw("keys.upload"))


func test_remaining_and_devices_send_an_empty_body_by_default() -> void:
	open()
	begin(client.keys.remaining)
	begin(client.keys.remaining, [{"deviceId": "device-2"}])
	begin(client.keys.devices)
	begin(client.keys.devices, [{"userId": "bob"}])
	check_eq([body("keys.remaining", 0), body("keys.remaining", 1)], [{}, {"deviceId": "device-2"}])
	check_eq([body("keys.devices", 0), body("keys.devices", 1)], [{}, {"userId": "bob"}])


func test_claim_revoke_and_safety_number_send_their_ids_and_nothing_else() -> void:
	open()
	begin(client.keys.claim, [CLAIM])
	begin(client.keys.revoke, [REVOKE])
	begin(client.keys.safety_number, [SAFETY])
	check_eq(body("keys.claim"), {"userId": "bob", "deviceId": "bob-phone"})
	check_eq(body("keys.revoke"), {"deviceId": "old-laptop"})
	check_eq(body("keys.safetyNumber"), {"peerUserId": "bob"})


# ----------------------------------------------------------------- the replies

func test_the_samples_set_exactly_the_fields_the_server_declares() -> void:
	for pair: Array in [
		["SignedPreKey", SIGNED], ["OneTimePreKey", ONE_TIME], ["PreKeyBundle", BUNDLE], ["DeviceKeyInfo", DEVICE],
		["UploadOneTimeKeysRequest", UPLOAD], ["RemainingKeysRequest", {"deviceId": ""}],
		["ClaimBundleRequest", CLAIM], ["DeviceKeysRequest", {"userId": ""}], ["RevokeDeviceRequest", REVOKE],
		["SafetyNumberRequest", SAFETY],
	]:
		check_eq(pair[1].keys(), declared(pair[0]), pair[0])
	# The server overwrites these two from the connection.
	var left_out := ["deviceId", "platform"]
	var publish := declared("PublishKeysRequest")
	check_eq(publish.filter(func(field: String) -> bool: return not PUBLISH.has(field)), left_out)
	check_eq(PUBLISH.keys(), publish.filter(func(field: String) -> bool: return field not in left_out))

	var types := {}
	for endpoint: Dictionary in inventory().endpoints:
		if endpoint.target.begins_with("keys."):
			types[endpoint.target] = [endpoint.requestType, endpoint.get("responseType")]
	check_eq(types, {
		"keys.publish": ["PublishKeysRequest", null],
		"keys.upload": ["UploadOneTimeKeysRequest", null],
		"keys.remaining": ["RemainingKeysRequest", "int"],
		"keys.claim": ["ClaimBundleRequest", "PreKeyBundle"],
		"keys.devices": ["DeviceKeysRequest", "List<DeviceKeyInfo>"],
		"keys.revoke": ["RevokeDeviceRequest", null],
		"keys.safetyNumber": ["SafetyNumberRequest", "string"],
	})


func test_claim_returns_the_bundle_with_the_key_material_as_sent() -> void:
	open()
	var pending := begin(client.keys.claim, [CLAIM])
	answer("keys.claim", BUNDLE.merged({"signedPreKey": SIGNED.merged({"createdAt": "1761100000000"}, true)}, true))
	check_eq(settled(pending), BUNDLE)


func test_a_claim_from_an_empty_pool_succeeds_without_a_one_time_key() -> void:
	open()
	var drained := without(BUNDLE, ["oneTimePreKey"])
	check_eq(round_trip(client.keys.claim, [CLAIM], "keys.claim", CLAIM, drained), drained)
	check_eq(round_trip(client.keys.claim, [CLAIM], "keys.claim", CLAIM, drained.merged({"oneTimePreKey": null})),
			drained, "a null")


func test_remaining_answers_a_bare_number() -> void:
	open()
	for pair: Array in [[37, 37], ["99", 99], [0, 0]]:
		check_eq(round_trip(client.keys.remaining, [], "keys.remaining", {}, pair[0]), pair[1])


func test_devices_answers_an_array_and_never_null() -> void:
	open()
	var laptop := {"deviceId": "bob-laptop", "platform": 3, "identityKey": OTK_2, "publishedAt": "1761000000000",
			"remainingOneTimeKeys": "0"}
	check_eq(round_trip(client.keys.devices, [{"userId": "bob"}], "keys.devices", {"userId": "bob"}, [DEVICE, laptop]),
			[DEVICE, laptop.merged({"publishedAt": 1761000000000, "remainingOneTimeKeys": 0}, true)])
	check_eq(round_trip(client.keys.devices, [{"userId": "nobody"}], "keys.devices", {"userId": "nobody"}, []), [])
	var pending := begin(client.keys.devices)
	answer_without_data("keys.devices")
	check_eq(settled(pending), [], "a reply without data")


func test_safety_number_answers_a_bare_string() -> void:
	open()
	var number := "12345 67890 13579 24680 11223 34455 66778 89900 10293 84756 56473 82910"
	check_eq(round_trip(client.keys.safety_number, [SAFETY], "keys.safetyNumber", SAFETY, number), number)


func test_publish_upload_and_revoke_return_nothing() -> void:
	open()
	var calls := [begin(client.keys.publish, [PUBLISH]), begin(client.keys.upload, [UPLOAD]),
			begin(client.keys.revoke, [REVOKE])]
	for target: String in ["keys.publish", "keys.upload", "keys.revoke"]:
		answer_without_data(target)
	check_eq(calls.map(settled), [null, null, null])


# ---------------------------------------------------------------- the refusals

func test_each_refusal_keeps_its_code_and_message_and_is_not_retried() -> void:
	open()
	var calls := [
		[begin(client.keys.publish, [PUBLISH]), "keys.publish", ImErrorCode.InvalidArgument,
				"signedPreKey signature does not verify against identityKey"],
		[begin(client.keys.upload, [UPLOAD]), "keys.upload", ImErrorCode.NotFound,
				"device has not published its identity key"],
		[begin(client.keys.claim, [{"userId": "", "deviceId": "bob-phone"}]), "keys.claim",
				ImErrorCode.InvalidArgument, "userId is required"],
		[begin(client.keys.revoke, [{"deviceId": ""}]), "keys.revoke", ImErrorCode.InvalidArgument,
				"deviceId is required"],
		[begin(client.keys.safety_number, [{"peerUserId": "carol"}]), "keys.safetyNumber", ImErrorCode.NotFound,
				"one of the parties has published no keys"],
	]
	for call: Array in calls:
		refuse(call[1], call[2], call[3], "trace-" + call[1])
	step(1000)
	for call: Array in calls:
		check_refused(call[0], call[2], call[1], false, "trace-" + call[1])
		check_eq(call[0].result.error.message, call[3])
		check_eq(requests(call[1]).size(), 1, "times sent: " + call[1])
	check_eq(client.get_state(), State.OPEN)
	check_eq(errors.size(), 0, "errors raised for the refusal of one call")


func check_publish_refused(code: int, message: String, algorithm: String) -> void:
	open()
	var pending := begin(client.keys.publish, [PUBLISH.merged({"algorithm": algorithm}, true)])
	refuse("keys.publish", code, message)
	check_refused(pending, code, "keys.publish")
	check_eq(pending.result.error.message, message)


func test_publish_with_an_unknown_algorithm() -> void:
	check_publish_refused(ImErrorCode.UnsupportedOperation, "unknown algorithm 'x3dh-rot13-v1'", "x3dh-rot13-v1")


func test_publish_from_an_eleventh_device() -> void:
	check_publish_refused(ImErrorCode.QuotaExceeded, "a user may publish at most 10 devices", ALGORITHM)


func test_a_refused_claim_without_data_is_an_error_and_not_sent_again() -> void:
	open()
	var revoked := begin(client.keys.claim, [CLAIM])
	answer_without_data("keys.claim", 1002, "device has published no keys")
	var unavailable := begin(client.keys.claim, [{"userId": "carol", "deviceId": "carol-phone"}])
	answer_without_data("keys.claim", 1005, "key directory is unavailable")
	check_refused(revoked, ImErrorCode.NotFound, "keys.claim")
	check_eq(revoked.result.error.message, "device has published no keys")
	# Retryable, and still not retried: a claim is a write.
	check_refused(unavailable, ImErrorCode.ServiceUnavailable, "keys.claim", true)
	step(1000)
	check_eq(requests("keys.claim").size(), 2)


func test_never_sends_a_claim_again_whose_reply_was_lost() -> void:
	open()
	var pending := begin(client.keys.claim, [CLAIM])
	step(200)
	check(pending.result != null and pending.result.error != null, "did not time out")
	step(1000)
	check_eq(requests("keys.claim").size(), 1)
	reconnect()
	check_eq(requests("keys.claim").size(), 0, "sent again on the next connection")


func test_writes_no_key_material_into_the_log() -> void:
	open()
	begin(client.keys.publish, [PUBLISH])
	begin(client.keys.claim, [CLAIM])
	begin(client.keys.upload, [UPLOAD])
	answer_without_data("keys.publish")
	answer("keys.claim", BUNDLE)
	refuse("keys.upload", 1001, "no valid one-time prekeys supplied")
	var lines := str(await client.log.read())
	check("connected" in lines, "the log is empty")
	for secret: String in [IDENTITY, SPK_PUBLIC, SPK_SIGNATURE, OTK_1, OTK_2]:
		check(not secret in lines, "key material reached the log")


func test_the_server_pushes_nothing_about_keys() -> void:
	var about_keys := RegEx.create_from_string("(?i)key|identity|e2ee")
	var targets: Dictionary = inventory().pushTargets
	check(not targets.is_empty(), "no push targets in the inventory")
	for name: String in targets:
		check(about_keys.search(name + targets[name]) == null, "%s needs a subscription" % targets[name])


# ------------------------------------------------------- not in the TypeScript file

func test_devices_survives_an_item_that_is_not_an_object() -> void:
	open()
	check_eq(round_trip(client.keys.devices, [], "keys.devices", {}, [null, DEVICE]), [DEVICE])

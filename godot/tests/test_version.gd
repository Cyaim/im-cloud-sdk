extends "support/test_case.gd"
## Ported from typescript/test/version.test.ts. Its fourth test covers a deprecated alias this package
## never had.

const ImSdk := preload("res://addons/cyaim_im/im_sdk.gd")


func test_keeps_package_version_equal_to_plugin_cfg() -> void:
	var manifest := ConfigFile.new()
	check_eq(manifest.load("res://addons/cyaim_im/plugin.cfg"), OK)
	check_eq(ImSdk.PACKAGE_VERSION, manifest.get_value("plugin", "version"))


func test_is_on_the_same_version_as_the_other_platforms() -> void:
	for path: String in ["typescript/package.json", "unity/package.json"]:
		var manifest: Dictionary = JSON.parse_string(read_sdk_file(path))
		check_eq(manifest.version, ImSdk.PACKAGE_VERSION, path)

	var elsewhere := {
		"kotlin/build.gradle.kts": '(?m)^version\\s*=\\s*"([^"]+)"',
		"flutter/pubspec.yaml": "(?m)^version:\\s*(\\S+)",
		"swift/Sources/CyaimIM/ImSdk.swift": 'packageVersion\\s*=\\s*"([^"]+)"',
	}
	for path: String in elsewhere:
		var found := RegEx.create_from_string(elsewhere[path]).search(read_sdk_file(path))
		check_eq(found.get_string(1) if found else "", ImSdk.PACKAGE_VERSION, path)


func test_keeps_contract_version_equal_to_the_endpoint_inventory() -> void:
	var inventory: Dictionary = JSON.parse_string(read_sdk_file("endpoint-inventory.json"))
	check_eq(ImSdk.CONTRACT_VERSION, inventory.contractVersion)

extends SceneTree
## Runs every `test_*` method of every tests/test_*.gd, each on a fresh instance:
##
##     godot --headless --path godot -s tests/run.gd
##
## Exits 1 when anything failed. A test fails when an expectation does, when any script error is
## raised while it runs, when it checks nothing, or when it does not finish. The script-error rule
## needs the Logger class, so running the tests takes Godot 4.5 or later; the addon itself does not.

const TESTS_DIR := "res://tests"
const DEADLINE_MS := 10000

var _error_log: RefCounted


func _initialize() -> void:
	if not ClassDB.class_exists("Logger"):
		printerr("the test runner needs Godot 4.5 or later")
		quit(1)
		return
	_error_log = load("res://tests/support/error_log.gd").new()
	OS.call("add_logger", _error_log)
	_run()


func _run() -> void:
	var total := 0
	var failed := 0

	for file in DirAccess.get_files_at(TESTS_DIR):
		if not (file.begins_with("test_") and file.ends_with(".gd")):
			continue
		var script: GDScript = load(TESTS_DIR.path_join(file))
		if script == null or not script.can_instantiate():
			total += 1
			failed += 1
			print("FAIL %s\n     does not compile" % file)
			continue

		for method in script.get_script_method_list():
			var name: String = method.name
			if not name.begins_with("test_"):
				continue
			var failures := await _run_one(script, name)
			total += 1
			if failures.is_empty():
				print("ok   %s %s" % [file, name])
			else:
				failed += 1
				print("FAIL %s %s\n     %s" % [file, name, "\n     ".join(failures)])

	print("total: %d failed: %d" % [total, failed])
	if total == 0:
		printerr("no tests were found")
	# The engine logs while it shuts down, when this script can no longer run.
	OS.call("remove_logger", _error_log)
	quit(1 if failed > 0 or total == 0 else 0)


func _run_one(script: GDScript, method: String) -> PackedStringArray:
	_error_log.take()
	_error_log.take_warnings()
	var test: RefCounted = script.new()
	test.engine_log = _error_log
	var progress := {"done": false}
	_drive(test, method, progress)

	var deadline := Time.get_ticks_msec() + DEADLINE_MS
	while not progress.done and Time.get_ticks_msec() < deadline:
		await process_frame

	var failures: PackedStringArray = test.failures
	if not progress.done:
		failures.append("did not finish in %d ms" % DEADLINE_MS)
	test.after_each()
	failures.append_array(_error_log.take())
	if test.checks == 0:
		failures.append("checked nothing")
	return failures


func _drive(test: RefCounted, method: String, progress: Dictionary) -> void:
	await test.call(method)
	progress.done = true

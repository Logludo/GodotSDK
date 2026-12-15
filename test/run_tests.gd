extends SceneTree

## Headless verification test suite for LogLudo Godot SDK (`godot --headless -s test/run_tests.gd`).

const LogLudoScript := preload("res://addons/logludo/logludo.gd")

var _failures: int = 0


func _assert(cond: bool, label: String) -> void:
	if not cond:
		_failures += 1
		push_error("ASSERT FAILED: " + label)
	else:
		print("PASS: " + label)


func _initialize() -> void:
	var sdk: Node = LogLudoScript.new()
	sdk.name = "LogLudo"
	root.add_child(sdk)

	sdk.configure({
		"game_id": "test_godot_game",
		"api_url": "http://127.0.0.1:9/v0",
		"auto_flush": false,
		"storage_prefix": "logludo_test_%d" % Time.get_ticks_usec(),
		"debug": true,
	})
	sdk.init()

	_assert(sdk.initialized, "SDK initializes cleanly")
	_assert(sdk.bucket >= 1 and sdk.bucket <= 10, "Bucket is 1..10")
	_assert(sdk.session_count >= 1, "Session count increments")
	_assert(sdk._event_buffer.size() == 1 and sdk._event_buffer[0]["event_name"] == "session_start", "Automatic session_start queued")

	# Aggregators
	sdk.aggregate_add("coins_spent", 25, "sum")
	sdk.aggregate_add("coins_spent", 15, "sum")
	_assert(int(sdk.aggregate_pop("coins_spent")) == 40, "Sum aggregator accumulates and pops")

	sdk.aggregate_add("frame_ms", 16.0, "average")
	sdk.aggregate_add("frame_ms", 20.0, "average")
	_assert(is_equal_approx(float(sdk.aggregate_pop("frame_ms")), 18.0), "Average aggregator averages and pops")

	sdk.aggregate_add("weapon", "sword", "frequency")
	sdk.aggregate_add("weapon", "sword", "frequency")
	sdk.aggregate_add("weapon", "bow", "frequency")
	var freq: Array = sdk.aggregate_pop("weapon")
	_assert(freq.size() == 2 and freq[0]["item"] == "sword" and int(freq[0]["count"]) == 2, "Frequency aggregator sorts top items")

	# Funnels (once per device)
	sdk.funnel_step("tutorial_start")
	sdk.funnel_step("tutorial_start")
	sdk.funnel_step("tutorial_jump")
	var funnel_events := sdk._event_buffer.filter(func(e): return e["event_name"] == "progression")
	_assert(funnel_events.size() == 2, "Funnel steps deduplicate per device")
	_assert(funnel_events[1]["payload"]["prior_steps"].has("tutorial_start"), "Funnel step includes prior_steps")

	# Experiments deterministic bucketing
	var b1: bool = sdk.experiment("fast_respawn", 50)
	var b2: bool = sdk.experiment("fast_respawn", 50)
	_assert(b1 == b2, "Experiment bucketing is deterministic")

	# Path minification + links
	var link_id: String = sdk.start_link("combat")
	_assert(link_id.begins_with("combat_"), "start_link prefixes with scope")
	var minified: String = sdk.minify_path([[0, 0], [5, 0], [10, 0], [20, 15]], 20, 15, 60)
	_assert(minified == "0,0;10,0;20,15", "RDP path minification removes collinear midpoint")

	# Spatial event normalization & dedup
	sdk.send_event("gameplay", {
		"action": "player_death",
		"x": 128.456,
		"y": -42.123,
		"link_scope": "combat",
		"scenelytics": {"type": "point", "pointType": "x", "color": "red"},
	})
	sdk.send_event("gameplay", {
		"action": "player_death",
		"x": 128.456,
		"y": -42.123,
		"link_scope": "combat",
		"scenelytics": {"type": "point", "pointType": "x", "color": "red"},
	})
	var death_events := sdk._event_buffer.filter(func(e): return e["event_name"] == "gameplay" and e["payload"].get("action") == "player_death")
	_assert(death_events.size() == 1, "Canonical dedup suppresses duplicate event within window")
	_assert(death_events[0]["payload"]["scenelytics"]["link_id"] == link_id, "link_scope resolves to active link_id")

	# Invalid category rejected
	var pre_size: int = sdk._event_buffer.size()
	sdk.send_event("not_a_category", {"foo": "bar"})
	_assert(sdk._event_buffer.size() == pre_size, "Invalid event category is dropped")

	# Safe runtime helpers (GDScript try/catch alternative)
	var probe_node := Node2D.new()
	probe_node.name = "ProbeNode"
	_assert(sdk.safe_get(null, &"health", 42) == 42, "safe_get returns default on null")
	_assert(sdk.safe_get(probe_node, &"nonexistent_prop", "fallback") == "fallback", "safe_get returns default on missing prop")
	_assert(sdk.safe_get({"health": 7}, &"health", 0) == 7, "safe_get reads Dictionary keys safely")
	_assert(sdk.safe_call(probe_node, &"missing_method", [], "ok") == "ok", "safe_call returns default on missing method")
	_assert(sdk.safe_script_name(probe_node, "none") == "ProbeNode", "safe_script_name falls back to Node name")
	_assert(sdk.inc_meta(probe_node, &"ll_deaths") == 1 and sdk.inc_meta(probe_node, &"ll_deaths") == 2, "inc_meta increments safely")
	probe_node.free()
	_assert(sdk.safe_get(probe_node, &"position", Vector2.ZERO) == Vector2.ZERO, "safe_get handles freed Objects without crashing")

	if _failures > 0:
		quit(1)
	else:
		print("ALL GODOT SDK TESTS PASSED!")
		quit(0)

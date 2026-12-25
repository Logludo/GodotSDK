extends Node
## LogLudo Analytics SDK for Godot 4.x
##
## Zero-dependency, privacy-first telemetry, SceneLytics spatial heatmaps,
## progression funnels, in-memory aggregators, crash recovery, and A/B experiments.
## Autoloaded as `LogLudo` (at `/root/LogLudo`).

const SDK_VERSION := "godot-1.0.0"
const DEFAULT_API_URL := "https://api.logludo.com/v0"
const GAME_ID_PLACEHOLDER := "__LOGLUDO_INJECT_GAME_ID_HERE__"
const MAX_OFFLINE_EVENTS := 400
const MAX_BATCH_SIZE := 50
const DEFAULT_TILE_SIZE := 3000
const MAX_CAPTURE_DIM := 18000

const ALLOWED_CATEGORIES := {
	"session_start": true,
	"session_end": true,
	"error": true,
	"progression": true,
	"monetization": true,
	"gameplay": true,
	"design": true,
	"performance": true,
}

signal experiments_ready(flags: Dictionary)
signal capture_completed(scene_name: String, success: bool)

# --- Public State (mirrors GameMaker & JS SDKs) ---
var initialized: bool = false
var session_id: String = ""
var bucket: int = 1
var days_since_install: int = 0
var session_count: int = 0
var active_mask: int = 0
var first_open_date: int = 0
var install_time: int = 0
var is_first_session_today: bool = false
var is_dev: bool = false
var is_web: bool = false

var active_experiments: Array[String] = []
var experiment_flags: Dictionary = {}
var experiments_loaded: bool = false

# --- Configuration ---
var _settings: Dictionary = {
	"game_id": GAME_ID_PLACEHOLDER,
	"api_url": DEFAULT_API_URL,
	"game_version": "1.0.0",
	"log_level": "info",
	"capture_crashes": true,
	"auto_performance": true,
	"performance_delay_ms": 10000,
	"performance_interval_ms": 60000,
	"capture_hotkeys_enabled": true,
	"capture_require_modifier": true,
	"capture_3d_mode": "topdown",
	"capture_tile_size": DEFAULT_TILE_SIZE,
	"auto_flush": true,
	"auto_flush_on_scene_change": false,
	"batch_limit": 10,
	"flush_interval_ms": 60000,
	"dedup_window_ms": 2000,
	"default_experiment_percentage": 50,
	"storage_prefix": "logludo",
	"session_start_payload": {},
	"explicit_debug": null,
	"build_type": "",
	"plane_3d": "xz",
	"playtest_mode": false,
}

# --- Internal Queues & Guards ---
var _completed_funnel_steps: Array[String] = []
var _completed_funnel_dropoffs: Array[String] = []
var _event_buffer: Array[Dictionary] = []
var _buffer_raws: Array[String] = []
var _pending_batch_count: int = 0
var _is_flushing: bool = false
var _flush_queued: bool = false
var _flush_queued_force: bool = false
var _offline_dirty: bool = false
var _retry_after_ms: int = 0
var _retry_backoff_ms: int = 0

var _recent_event_history: Array[Dictionary] = []
var _dedup_history_limit: int = 32
var _dedup_warned_ms: int = -99999

var _frame: int = 0
var _spam_tracker: Dictionary = {}
var _path_call_tracker: Dictionary = {}
var _rate_warned_ms: int = -99999
var _events_this_second: int = 0
var _last_event_second: int = 0
var _last_flush_ms: int = 0
var _last_save_ms: int = 0
var _game_id_warned: bool = false
var _session_start_ms: int = 0
var _session_ended: bool = false

# --- Scene & Performance Tracking ---
var _current_scene_id: int = 0
var _current_scene_name: String = "main"
var _scene_enter_ms: int = 0
var _scene_ping_sent: bool = false
var _last_perf_ping_ms: int = 0
var _flush_next_scene_entry: bool = false

# --- Experiments ---
var _experiment_ready_callbacks: Array[Callable] = []
var _experiment_warned: Dictionary = {}
var _exp_timeout_timer: Timer = null

# --- Scenelytics Spatial & Aggregators ---
var _tracked_paths: Dictionary = {}
var _active_links: Dictionary = {}
var _link_seq: int = 0
var _aggregates: Dictionary = {}
var _current_ui_screen: String = ""
var _ui_screen_visits: Dictionary = {}
var _ui_impressions_sent: Dictionary = {}
var _ui_click_history: Dictionary = {}
var _ui_hover_started_ms: Dictionary = {}

# --- SceneLytics Capture State ---
var _is_capturing: bool = false
var _capture_active_requests: int = 0
var _capture_queue: Dictionary = {
	"game_id": "",
	"active": false,
	"attempting_scene": "",
	"completed_scenes": [],
	"skipped_scenes": [],
}
var _hotkey_f9_was_pressed: bool = false
var _hotkey_f10_was_pressed: bool = false

# --- HTTP Nodes ---
var _telemetry_http: HTTPRequest = null
var _experiments_http: HTTPRequest = null
var _config_http: HTTPRequest = null
var _configured_sample_rate: float = 1.0
var _session_sample_rate: float = 1.0
var _is_session_sampled: bool = true
var _playlytics: Node = null


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	_apply_project_settings()
	_setup_http_nodes()
	init()


func _notification(what: int) -> void:
	if what == NOTIFICATION_WM_CLOSE_REQUEST or what == NOTIFICATION_EXIT_TREE:
		_end_session("normal_quit")
	elif what == NOTIFICATION_APPLICATION_PAUSED or what == NOTIFICATION_APPLICATION_FOCUS_OUT:
		if initialized and not _event_buffer.is_empty():
			save_offline()
			if bool(_settings.get("auto_flush", true)):
				flush(false)


func _process(_delta: float) -> void:
	if not initialized:
		return

	_frame += 1
	var now_ms := Time.get_ticks_msec()

	# 1. Detect SceneTree root scene changes automatically
	var tree := get_tree()
	if tree != null:
		var cur_scene := tree.current_scene
		var cur_id := cur_scene.get_instance_id() if is_instance_valid(cur_scene) else 0
		if cur_id != 0 and cur_id != _current_scene_id:
			var detected_name := _extract_scene_name(cur_scene)
			_on_scene_changed(cur_id, detected_name)

	# 2. Sample tracked Scenelytics paths
	_sample_tracked_paths()

	# 3. Automatic scene performance ping
	if bool(_settings.get("auto_performance", true)) and not _is_capturing:
		var delay_ms := maxi(1000, int(_settings.get("performance_delay_ms", 10000)))
		var interval_ms := maxi(0, int(_settings.get("performance_interval_ms", 0)))
		if not _scene_ping_sent and (now_ms - _scene_enter_ms) >= delay_ms:
			_emit_performance_ping()
			_scene_ping_sent = true
			_last_perf_ping_ms = now_ms
		elif _scene_ping_sent and interval_ms > 0 and (now_ms - _last_perf_ping_ms) >= interval_ms:
			_emit_performance_ping()
			_last_perf_ping_ms = now_ms

	# 4. Periodic flush & offline persistence
	if bool(_settings.get("auto_flush", true)):
		var flush_interval := int(_settings.get("flush_interval_ms", 60000))
		if (now_ms - _last_flush_ms) >= flush_interval:
			if not _event_buffer.is_empty() and not _is_flushing:
				flush(false)

	if _offline_dirty and (now_ms - _last_save_ms) >= 5000:
		save_offline()
		_last_save_ms = now_ms

	# 5. Dev-only SceneLytics capture hotkeys (Ctrl+Shift+F9 / Ctrl+Shift+F10)
	if is_dev and bool(_settings.get("capture_hotkeys_enabled", true)):
		_poll_capture_hotkeys()


# ==============================================================================
# CONFIGURATION & LIFECYCLE
# ==============================================================================

func _apply_project_settings() -> void:
	if ProjectSettings.has_setting("logludo/game_id"):
		var ps_gid := str(ProjectSettings.get_setting("logludo/game_id", "")).strip_edges()
		if _is_valid_game_id(ps_gid):
			_settings["game_id"] = ps_gid
	if ProjectSettings.has_setting("logludo/api_url"):
		var ps_url := str(ProjectSettings.get_setting("logludo/api_url", "")).strip_edges()
		if not ps_url.is_empty():
			_settings["api_url"] = ps_url
	if ProjectSettings.has_setting("logludo/log_level"):
		var ps_lvl := str(ProjectSettings.get_setting("logludo/log_level", "info")).strip_edges()
		if not ps_lvl.is_empty():
			_settings["log_level"] = ps_lvl
	if ProjectSettings.has_setting("logludo/capture_crashes"):
		_settings["capture_crashes"] = bool(ProjectSettings.get_setting("logludo/capture_crashes", true))
	if ProjectSettings.has_setting("logludo/capture_hotkeys_enabled"):
		_settings["capture_hotkeys_enabled"] = bool(ProjectSettings.get_setting("logludo/capture_hotkeys_enabled", true))
	if ProjectSettings.has_setting("logludo/capture_require_modifier"):
		_settings["capture_require_modifier"] = bool(ProjectSettings.get_setting("logludo/capture_require_modifier", true))
	if ProjectSettings.has_setting("logludo/auto_performance"):
		_settings["auto_performance"] = bool(ProjectSettings.get_setting("logludo/auto_performance", true))
	if ProjectSettings.has_setting("logludo/playtest_mode"):
		_settings["playtest_mode"] = bool(ProjectSettings.get_setting("logludo/playtest_mode", false))

	var app_ver := str(ProjectSettings.get_setting("application/config/version", "")).strip_edges()
	if not app_ver.is_empty():
		_settings["game_version"] = app_ver


func _setup_http_nodes() -> void:
	if _telemetry_http == null:
		_telemetry_http = HTTPRequest.new()
		_telemetry_http.name = "LogLudoTelemetryHTTP"
		_telemetry_http.timeout = 15.0
		add_child(_telemetry_http)
		_telemetry_http.request_completed.connect(_on_telemetry_request_completed)

	if _experiments_http == null:
		_experiments_http = HTTPRequest.new()
		_experiments_http.name = "LogLudoExperimentsHTTP"
		_experiments_http.timeout = 10.0
		add_child(_experiments_http)
		_experiments_http.request_completed.connect(_on_experiments_request_completed)

	if _config_http == null:
		_config_http = HTTPRequest.new()
		_config_http.name = "LogLudoConfigHTTP"
		_config_http.timeout = 10.0
		add_child(_config_http)
		_config_http.request_completed.connect(_on_config_request_completed)


func configure(options: Dictionary = {}) -> void:
	if options.is_empty():
		return

	var was_configured := _is_valid_game_id(str(_settings.get("game_id", "")))

	var key_map := {
		"gameId": "game_id",
		"game_ID": "game_id",
		"apiUrl": "api_url",
		"gameVersion": "game_version",
		"appVersion": "game_version",
		"app_version": "game_version",
		"logLevel": "log_level",
		"captureCrashes": "capture_crashes",
		"autoPerformance": "auto_performance",
		"performanceDelayMs": "performance_delay_ms",
		"performanceIntervalMs": "performance_interval_ms",
		"captureHotkeysEnabled": "capture_hotkeys_enabled",
		"captureRequireModifier": "capture_require_modifier",
		"capture3dMode": "capture_3d_mode",
		"captureTileSize": "capture_tile_size",
		"autoFlush": "auto_flush",
		"autoFlushOnSceneChange": "auto_flush_on_scene_change",
		"autoFlushOnRoomEntry": "auto_flush_on_scene_change",
		"auto_flush_on_room_entry": "auto_flush_on_scene_change",
		"batchLimit": "batch_limit",
		"flushIntervalMs": "flush_interval_ms",
		"dedupWindowMs": "dedup_window_ms",
		"defaultExperimentPercentage": "default_experiment_percentage",
		"storagePrefix": "storage_prefix",
		"sessionStartPayload": "session_start_payload",
		"buildType": "build_type",
		"debug": "explicit_debug",
		"plane3d": "plane_3d",
	}

	for raw_key in options.keys():
		var k: String = str(raw_key)
		var target_key: String = key_map.get(k, k)
		if target_key == "batch_limit":
			_settings["_custom_batch_limit"] = true
		elif target_key == "flush_interval_ms":
			_settings["_custom_flush_interval"] = true
		if target_key == "api_url":
			var cleaned := str(options[raw_key]).strip_edges().trim_suffix("/")
			if not cleaned.is_empty():
				_settings[target_key] = cleaned
		else:
			_settings[target_key] = options[raw_key]

	_refresh_runtime_flags()

	if initialized and not was_configured and _is_valid_game_id(str(_settings.get("game_id", ""))):
		_game_id_warned = false
		save_device_data()
		_load_cached_config()
		_lock_session_sampling()
		fetch_config()
		fetch_experiments()
		if not _event_buffer.is_empty():
			flush(false)


func init(options: Dictionary = {}) -> Node:
	if not options.is_empty():
		configure(options)

	if initialized:
		return self

	initialized = true
	_session_ended = false
	_refresh_runtime_flags()

	var now_sec := int(Time.get_unix_time_from_system())
	var now_ms := Time.get_ticks_msec()
	_session_start_ms = now_ms
	_scene_enter_ms = now_ms
	_last_flush_ms = now_ms
	_last_save_ms = now_ms
	session_id = "sess_%d_%d" % [now_sec, Time.get_ticks_usec()]

	var tree := get_tree()
	if tree != null and is_instance_valid(tree.current_scene):
		_current_scene_id = tree.current_scene.get_instance_id()
		_current_scene_name = _extract_scene_name(tree.current_scene)

	# 1. Load unsent offline buffer
	_load_offline_buffer()

	# 2. Load or initialize anonymous device cohort data
	_load_or_create_device_data(now_sec)

	if not _is_valid_game_id(str(_settings.get("game_id", ""))) and not _game_id_warned:
		_game_id_warned = true
		_log("errors", ">> LOGLUDO WARNING: game_id is not configured. Set ProjectSettings 'logludo/game_id' or call LogLudo.configure({ \"game_id\": \"...\" }). Telemetry uploads are paused until configured.")

	# 3. Load cached sampling config & experiment flags, then fetch latest
	_load_cached_config()
	_lock_session_sampling()
	fetch_config()
	_load_cached_experiments()
	fetch_experiments()

	# 4. Recover & emit any crash or previous-session script errors
	_flush_pending_crash_file()
	if bool(_settings.get("capture_crashes", true)):
		_scan_previous_godot_log()

	# 5. Load dev SceneLytics capture queue & resume if interrupted
	if is_dev:
		_load_capture_queue()
		if bool(_capture_queue.get("active", false)):
			call_deferred("_resume_capture_tour_if_needed")

	# 6. Emit automatic session_start
	var env_info := _detect_environment()
	var start_payload := {
		"app_version": str(_settings.get("game_version", "1.0.0")),
		"sdk_version": SDK_VERSION,
		"sdk_engine": "Godot",
		"engine_version": str(Engine.get_version_info().get("string", "4.x")),
		"platform": env_info["platform"],
		"client_type": env_info["client_type"],
		"os_info": env_info["os_info"],
		"device_model": env_info["device_model"],
		"days_since_install": days_since_install,
		"test_bucket": bucket,
		"session_count": session_count,
		"active_mask": active_mask,
		"first_open_date": first_open_date,
		"is_first_session_today": is_first_session_today,
		"scene_name": _current_scene_name,
	}
	var extra_start = _settings.get("session_start_payload", {})
	if extra_start is Dictionary:
		for k in extra_start.keys():
			start_payload[k] = extra_start[k]

	send_event("session_start", start_payload)
	if bool(_settings.get("playtest_mode", false)):
		call_deferred("enable_playlytics")
	return self


func _refresh_runtime_flags() -> void:
	is_web = OS.has_feature("web") or OS.get_name() == "Web"

	var explicit_bt := str(_settings.get("build_type", ""))
	var explicit_dbg = _settings.get("explicit_debug", null)
	if explicit_bt == "run":
		is_dev = true
	elif explicit_bt == "build":
		is_dev = false
	elif explicit_dbg is bool:
		is_dev = bool(explicit_dbg)
	else:
		is_dev = OS.is_debug_build()

	if not _settings.has("_custom_batch_limit"):
		_settings["batch_limit"] = 4 if is_web else 10
	if not _settings.has("_custom_flush_interval"):
		_settings["flush_interval_ms"] = 2000 if is_dev else (5000 if is_web else 60000)


func is_dev_mode() -> bool:
	return is_dev


func _is_valid_game_id(gid: String) -> bool:
	var trimmed := gid.strip_edges()
	return not trimmed.is_empty() and not trimmed.contains("INJECT_GAME_ID")


func _log_rank(level: String) -> int:
	match level:
		"silent":
			return 0
		"errors":
			return 1
		"info":
			return 2
		"verbose":
			return 3
		_:
			return 2


func _log(level: String, msg: String) -> void:
	if not is_dev and level != "errors":
		return
	var cfg_level := str(_settings.get("log_level", "info"))
	if _log_rank(cfg_level) >= _log_rank(level):
		if level == "errors":
			push_warning(msg)
		else:
			print(msg)


# ==============================================================================
# ENVIRONMENT & PERSISTENT STORAGE
# ==============================================================================

func _storage_path(suffix: String) -> String:
	var prefix := str(_settings.get("storage_prefix", "logludo")).strip_edges()
	if prefix.is_empty():
		prefix = "logludo"
	return "user://%s_%s.json" % [prefix, suffix]


func _read_text_file(path: String) -> String:
	if not FileAccess.file_exists(path):
		return ""
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return ""
	return f.get_as_text()


func _write_text_file(path: String, content: String) -> bool:
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		return false
	f.store_string(content)
	f.flush()
	return true


func _delete_file(path: String) -> void:
	if FileAccess.file_exists(path):
		var d := DirAccess.open(path.get_base_dir())
		if d != null:
			d.remove(path.get_file())


func _detect_environment() -> Dictionary:
	var os_name := OS.get_name()
	var platform := os_name
	var client_type := "Desktop"

	if is_web or os_name == "Web":
		platform = "Web"
		client_type = "Web"
	elif os_name == "Android" or os_name == "iOS":
		client_type = "Mobile"
	elif os_name == "Windows" or os_name == "macOS" or os_name.ends_with("BSD") or os_name == "Linux":
		if os_name.ends_with("BSD"):
			platform = "Linux"
		client_type = "Desktop"
	else:
		platform = os_name if not os_name.is_empty() else "Unknown"
		client_type = "Unknown"

	var device_model := "Unknown"
	if is_web and Engine.has_singleton("JavaScriptBridge"):
		var jb := Engine.get_singleton("JavaScriptBridge")
		if jb != null and jb.has_method("eval"):
			var ua = jb.call("eval", "navigator.userAgent", true)
			if ua != null:
				device_model = _parse_browser_from_ua(str(ua))
	else:
		var model := OS.get_model_name().strip_edges()
		if not model.is_empty() and model != "GenericDevice":
			device_model = model
		else:
			var adapter := ""
			if DisplayServer.get_name() != "headless":
				adapter = RenderingServer.get_video_adapter_name().strip_edges()
			if not adapter.is_empty():
				device_model = adapter
			else:
				var proc := OS.get_processor_name().strip_edges()
				if not proc.is_empty():
					device_model = proc

	return {
		"platform": platform,
		"client_type": client_type,
		"os_info": platform,
		"device_model": device_model,
	}


func _parse_browser_from_ua(ua: String) -> String:
	var low := ua.to_lower()
	if low.contains("edg/"):
		return "Edge"
	if low.contains("opr/") or low.contains("opera"):
		return "Opera"
	if low.contains("chrome") or low.contains("crios"):
		return "Chrome"
	if low.contains("firefox") or low.contains("fxios"):
		return "Firefox"
	if low.contains("safari"):
		return "Mobile Safari" if (low.contains("iphone") or low.contains("ipad") or low.contains("mobile")) else "Safari"
	return "Browser"


func _today_utc_str(unix_sec: int) -> String:
	var dt := Time.get_datetime_dict_from_unix_time(unix_sec)
	return "%d-%d-%d" % [int(dt.get("year", 1970)), int(dt.get("month", 1)), int(dt.get("day", 1))]


func _load_offline_buffer() -> void:
	var raw := _read_text_file(_storage_path("offline"))
	if raw.is_empty():
		return
	var parsed = JSON.parse_string(raw)
	if parsed is Array:
		var arr: Array = parsed
		if arr.size() > MAX_OFFLINE_EVENTS:
			arr = arr.slice(arr.size() - MAX_OFFLINE_EVENTS)
		_event_buffer.clear()
		_buffer_raws.clear()
		for item in arr:
			if item is Dictionary and item.has("event_name"):
				_event_buffer.append(item)
				_buffer_raws.append("")
		_offline_dirty = not _event_buffer.is_empty()


func save_offline() -> void:
	if not _offline_dirty:
		return
	if _write_text_file(_storage_path("offline"), JSON.stringify(_event_buffer)):
		_offline_dirty = false


func _load_or_create_device_data(now_sec: int) -> void:
	var today_str := _today_utc_str(now_sec)
	var reset := false
	install_time = now_sec
	var gid := str(_settings.get("game_id", ""))

	var raw := _read_text_file(_storage_path("device"))
	if not raw.is_empty():
		var parsed = JSON.parse_string(raw)
		if parsed is Dictionary:
			var d: Dictionary = parsed
			var saved_gid := str(d.get("game_id", ""))
			if _is_valid_game_id(gid) and _is_valid_game_id(saved_gid) and saved_gid != gid:
				reset = true
			else:
				if d.has("bucket"):
					bucket = clampi(int(d["bucket"]), 1, 10)
				if d.has("install_time"):
					install_time = int(d["install_time"])
				if d.has("session_count"):
					session_count = int(d["session_count"])
				if d.has("active_mask"):
					active_mask = int(d["active_mask"])
				if d.has("first_open_date"):
					first_open_date = int(d["first_open_date"])

				_completed_funnel_steps.clear()
				var steps = d.get("completed_funnel_steps", [])
				if steps is Array:
					for s in steps:
						_completed_funnel_steps.append(str(s))

				_completed_funnel_dropoffs.clear()
				var dropoffs = d.get("completed_funnel_dropoffs", [])
				if dropoffs is Array:
					for s in dropoffs:
						_completed_funnel_dropoffs.append(str(s))

				if first_open_date < 1000000000:
					first_open_date = now_sec
				var last_date := str(d.get("last_session_date", ""))
				is_first_session_today = (last_date != today_str)
		else:
			reset = true
	else:
		reset = true

	if reset:
		randomize()
		bucket = randi_range(1, 10)
		first_open_date = now_sec
		session_count = 0
		active_mask = 0
		install_time = now_sec
		is_first_session_today = true
		_completed_funnel_steps.clear()
		_completed_funnel_dropoffs.clear()

	session_count += 1
	days_since_install = maxi(0, int(floor(float(now_sec - first_open_date) / 86400.0)))
	if days_since_install <= 30:
		active_mask = active_mask | (1 << days_since_install)

	save_device_data()


func save_device_data() -> void:
	var now_sec := int(Time.get_unix_time_from_system())
	var device_data := {
		"game_id": str(_settings.get("game_id", "")),
		"bucket": bucket,
		"install_time": install_time,
		"session_count": session_count,
		"active_mask": active_mask,
		"first_open_date": first_open_date,
		"last_session_date": _today_utc_str(now_sec),
		"completed_funnel_steps": _completed_funnel_steps,
		"completed_funnel_dropoffs": _completed_funnel_dropoffs,
	}
	_write_text_file(_storage_path("device"), JSON.stringify(device_data))


# ==============================================================================
# CRASH RECOVERY & ERROR REPORTING
# ==============================================================================

func handle_error(
	message: String,
	stack_trace: String = "",
	severity: String = "error",
	extra: Dictionary = {}
) -> void:
	if not initialized:
		init()

	var crash_payload := {
		"action": "fatal_crash" if severity == "fatal_crash" else "runtime_error",
		"severity": severity,
		"message": message,
		"error_message": message,
		"stack_trace": stack_trace,
		"current_scene": _current_scene_name,
		"room_name": _current_scene_name,
	}
	for k in extra.keys():
		crash_payload[k] = extra[k]

	if bool(_settings.get("capture_crashes", true)) and severity == "fatal_crash":
		_write_text_file(_storage_path("crash"), JSON.stringify(crash_payload))

	send_event("error", crash_payload)
	if bool(_settings.get("auto_flush", true)):
		flush(true)


func handle_exception(message: String, stack_trace: String = "", extra: Dictionary = {}) -> void:
	handle_error(message, stack_trace, "fatal_crash", extra)


# ==============================================================================
# DEFENSIVE RUNTIME HELPERS (SAFE ALTERNATIVE TO TRY/CATCH IN GDSCRIPT)
# ==============================================================================

func safe_get(target: Variant, prop: StringName, default_val: Variant = null) -> Variant:
	if target == null:
		return default_val
	if target is Dictionary:
		var d: Dictionary = target
		if d.has(prop):
			return d[prop]
		var s := String(prop)
		return d.get(s, default_val)
	if target is Object:
		if not is_instance_valid(target):
			return default_val
		var obj := target as Object
		var s := String(prop)
		if s in obj:
			var val = obj.get(prop)
			return val if val != null else default_val
		return default_val
	return default_val


func safe_call(target: Variant, method: StringName, args: Array = [], default_val: Variant = null) -> Variant:
	if not (target is Object) or not is_instance_valid(target):
		return default_val
	var obj := target as Object
	if not obj.has_method(method):
		return default_val
	return obj.callv(method, args)


func safe_script_name(target: Variant, fallback: String = "unknown") -> String:
	if not (target is Object) or not is_instance_valid(target):
		return fallback
	var obj := target as Object
	var scr = obj.get_script()
	if scr != null and is_instance_valid(scr) and scr is Script:
		var gname := str((scr as Script).get_global_name()).strip_edges()
		if not gname.is_empty():
			return gname
	if obj is Node:
		var nm := str((obj as Node).name).strip_edges()
		if not nm.is_empty():
			return nm
	return fallback


func safe_scene_name(node: Variant = null) -> String:
	if node is Node and is_instance_valid(node):
		var n := node as Node
		if not n.scene_file_path.is_empty():
			return n.scene_file_path.get_file().get_basename()
		var nm := str(n.name).strip_edges()
		if not nm.is_empty():
			return nm
	return _current_scene_name if not _current_scene_name.is_empty() else "main"


func safe_group_count(group_name: StringName, context: Variant = null) -> int:
	var tree: SceneTree = null
	if context is Node and is_instance_valid(context) and (context as Node).is_inside_tree():
		tree = (context as Node).get_tree()
	if tree == null:
		tree = get_tree()
	if tree == null:
		return 0
	return tree.get_nodes_in_group(group_name).size()


func get_meta_safe(target: Variant, key: StringName, default_val: Variant = null) -> Variant:
	if not (target is Object) or not is_instance_valid(target):
		return default_val
	var obj := target as Object
	return obj.get_meta(key, default_val) if obj.has_meta(key) else default_val


func set_meta_safe(target: Variant, key: StringName, value: Variant) -> void:
	if not (target is Object) or not is_instance_valid(target):
		return
	(target as Object).set_meta(key, value)


func inc_meta(target: Variant, key: StringName, delta: int = 1) -> int:
	if not (target is Object) or not is_instance_valid(target):
		return 0
	var obj := target as Object
	var next_val := int(obj.get_meta(key, 0)) + delta
	obj.set_meta(key, next_val)
	return next_val


func _flush_pending_crash_file() -> void:
	var path := _storage_path("crash")
	var raw := _read_text_file(path)
	if raw.is_empty():
		return
	var parsed = JSON.parse_string(raw)
	if parsed is Dictionary:
		send_event("error", parsed)
	_delete_file(path)


func _scan_previous_godot_log() -> void:
	# Inspect rotated/previous Godot logs (if file logging is enabled) without touching current session log spam.
	var logs_dir := "user://logs"
	var dir := DirAccess.open(logs_dir)
	if dir == null:
		return

	var cursor_path := _storage_path("log_cursor")
	var cursor_raw := _read_text_file(cursor_path)
	var cursor: Dictionary = {}
	if not cursor_raw.is_empty():
		var parsed = JSON.parse_string(cursor_raw)
		if parsed is Dictionary:
			cursor = parsed

	var latest_prev_file := ""
	var latest_mtime: int = 0
	dir.list_dir_begin()
	var fname := dir.get_next()
	while not fname.is_empty():
		if not dir.current_is_dir() and fname.ends_with(".log") and fname != "godot.log":
			var full := "%s/%s" % [logs_dir, fname]
			var mtime := FileAccess.get_modified_time(full)
			if mtime > latest_mtime:
				latest_mtime = mtime
				latest_prev_file = full
		fname = dir.get_next()
	dir.list_dir_end()

	if latest_prev_file.is_empty():
		return

	if int(cursor.get("last_mtime", 0)) >= latest_mtime and str(cursor.get("last_file", "")) == latest_prev_file:
		return

	var log_text := _read_text_file(latest_prev_file)
	_write_text_file(cursor_path, JSON.stringify({
		"last_file": latest_prev_file,
		"last_mtime": latest_mtime,
	}))

	if log_text.is_empty():
		return

	var lines := log_text.split("\n")
	var captured_errors: Array[String] = []
	for i in range(lines.size()):
		var line := lines[i].strip_edges()
		if line.begins_with("SCRIPT ERROR:") or line.begins_with("USER ERROR:") or line.begins_with("ERROR:"):
			if line.contains("LOGLUDO"):
				continue
			var snippet := line
			if i + 1 < lines.size():
				var next_line := lines[i + 1].strip_edges()
				if next_line.begins_with("at:") or next_line.begins_with("GDScript backtrace"):
					snippet += "\n" + next_line
			captured_errors.append(snippet)
			if captured_errors.size() >= 3:
				break

	for err_msg in captured_errors:
		send_event("error", {
			"action": "previous_session_error",
			"severity": "error",
			"message": err_msg.split("\n")[0],
			"stack_trace": err_msg,
			"source_log": latest_prev_file.get_file(),
		})


# ==============================================================================
# SCENE TRANSITIONS & PERFORMANCE
# ==============================================================================

func _extract_scene_name(scene_node: Node) -> String:
	if not is_instance_valid(scene_node):
		return "unknown"
	var fp := scene_node.scene_file_path
	if not fp.is_empty():
		return fp.get_file().get_basename()
	var nm := str(scene_node.name).strip_edges()
	return nm if not nm.is_empty() else "unknown"


func enter_scene(scene_name: String) -> void:
	if not initialized:
		init()
	var clean := scene_name.strip_edges()
	if clean.is_empty() or clean == _current_scene_name:
		return
	_on_scene_changed(_current_scene_id, clean)


func _on_scene_changed(new_scene_id: int, new_scene_name: String) -> void:
	var now_ms := Time.get_ticks_msec()
	var prev_scene := _current_scene_name
	var elapsed_s := maxf(0.0, round(float(now_ms - _scene_enter_ms) / 100.0) / 10.0)

	if not prev_scene.is_empty() and prev_scene != new_scene_name and elapsed_s >= 0.2:
		send_event("gameplay", {
			"action": "scene_exit",
			"room_name": prev_scene,
			"scene_name": prev_scene,
			"next_scene": new_scene_name,
			"duration_seconds": elapsed_s,
			"is_session_exit": false,
		})

	_current_scene_id = new_scene_id
	_current_scene_name = new_scene_name
	_scene_enter_ms = now_ms
	_scene_ping_sent = false
	_last_perf_ping_ms = now_ms
	if _playlytics != null and _playlytics.has_method("record_scene"):
		_playlytics.record_scene(new_scene_name)
	_active_links.clear()

	# Clean up freed nodes from tracked_paths
	var keys := _tracked_paths.keys()
	for k in keys:
		var tr: Dictionary = _tracked_paths[k]
		var target_ref = tr.get("node_ref", null)
		if target_ref is WeakRef and not is_instance_valid(target_ref.get_ref()):
			_tracked_paths.erase(k)

	if _flush_next_scene_entry or bool(_settings.get("auto_flush_on_scene_change", false)):
		_flush_next_scene_entry = false
		flush(false)


func flush_on_scene_entry(auto_enable: Variant = null) -> void:
	if not initialized:
		init()
	if auto_enable is bool:
		_settings["auto_flush_on_scene_change"] = bool(auto_enable)
		if not bool(auto_enable):
			_flush_next_scene_entry = false
			return
	_flush_next_scene_entry = true


func flush_on_room_entry(auto_enable: Variant = null) -> void:
	flush_on_scene_entry(auto_enable)


func _emit_performance_ping() -> void:
	send_event("performance", {
		"action": "ping",
		"average_fps": roundi(Engine.get_frames_per_second()),
		"current_scene": _current_scene_name,
		"room_name": _current_scene_name,
	})


# ==============================================================================
# IN-MEMORY AGGREGATORS
# ==============================================================================

func aggregate_add(agg_name: String, value: Variant, agg_type: String = "sum") -> void:
	if agg_name.is_empty():
		return
	if not _aggregates.has(agg_name):
		var entry := {"type": agg_type}
		if agg_type == "sum":
			entry["value"] = 0.0
		elif agg_type == "average":
			entry["sum"] = 0.0
			entry["count"] = 0
		elif agg_type == "frequency":
			entry["map"] = {}
		_aggregates[agg_name] = entry

	var agg: Dictionary = _aggregates[agg_name]
	var t := str(agg.get("type", "sum"))
	if t == "sum":
		if value is int or value is float:
			agg["value"] = float(agg.get("value", 0.0)) + float(value)
	elif t == "average":
		if value is int or value is float:
			agg["sum"] = float(agg.get("sum", 0.0)) + float(value)
			agg["count"] = int(agg.get("count", 0)) + 1
	elif t == "frequency":
		var freq_map: Dictionary = agg["map"]
		var k := str(value)
		freq_map[k] = int(freq_map.get(k, 0)) + 1


func _format_aggregate(agg: Dictionary) -> Variant:
	var t := str(agg.get("type", ""))
	if t == "sum":
		var val := float(agg.get("value", 0.0))
		return int(val) if is_equal_approx(val, round(val)) else val
	if t == "average":
		var cnt := int(agg.get("count", 0))
		return (float(agg.get("sum", 0.0)) / float(cnt)) if cnt > 0 else 0.0
	if t == "frequency":
		var freq_map: Dictionary = agg.get("map", {})
		var items: Array[Dictionary] = []
		for k in freq_map.keys():
			items.append({"item": k, "count": int(freq_map[k])})
		items.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return int(a["count"]) > int(b["count"]))
		if items.size() > 10:
			items.resize(10)
		return items
	return null


func aggregate_pop(agg_name: String) -> Variant:
	if not _aggregates.has(agg_name):
		return null
	var res = _format_aggregate(_aggregates[agg_name])
	_aggregates.erase(agg_name)
	return res


func aggregate_get_all(pop: bool = false) -> Dictionary:
	var res := {}
	for k in _aggregates.keys():
		res[k] = _format_aggregate(_aggregates[k])
	if pop:
		_aggregates.clear()
	return res


# ==============================================================================
# PROGRESSION FUNNELS
# ==============================================================================

func funnel_step(step_id: String, payload: Dictionary = {}) -> void:
	if not initialized:
		init()
	var step_key := step_id.strip_edges().to_lower()
	if step_key.is_empty():
		return
	if _completed_funnel_steps.has(step_key):
		return

	var prior := _completed_funnel_steps.duplicate()
	_completed_funnel_steps.append(step_key)
	save_device_data()

	var p := payload.duplicate(true)
	p["action"] = "funnel_step"
	p["step_id"] = step_id
	p["step_name"] = step_id
	p["funnel_once"] = true
	if not p.has("prior_steps"):
		p["prior_steps"] = prior
	send_event("progression", p)


func funnel_dropoff(step_id: String, reason: String = "abandoned", payload: Dictionary = {}) -> void:
	if not initialized:
		init()
	var step_key := step_id.strip_edges().to_lower()
	if step_key.is_empty():
		return
	if _completed_funnel_steps.has(step_key) or _completed_funnel_dropoffs.has(step_key):
		return

	_completed_funnel_dropoffs.append(step_key)
	save_device_data()

	var p := payload.duplicate(true)
	p["action"] = "dropoff"
	p["step_id"] = step_id
	p["step_name"] = step_id
	p["dropoff_reason"] = reason
	p["funnel_once"] = true
	send_event("progression", p)


# ==============================================================================
# A/B EXPERIMENTS & FEATURE FLAGS
# ==============================================================================

func is_experiments_ready() -> bool:
	if not initialized:
		init()
	return experiments_loaded


func when_experiments_ready(callback: Callable, timeout_ms: int = 500) -> void:
	if not callback.is_valid():
		return
	if not initialized:
		init()
	if experiments_loaded:
		callback.call()
		return
	_experiment_ready_callbacks.append(callback)
	if timeout_ms > 0 and _exp_timeout_timer == null:
		_exp_timeout_timer = Timer.new()
		_exp_timeout_timer.one_shot = true
		_exp_timeout_timer.wait_time = maxf(0.05, float(timeout_ms) / 1000.0)
		add_child(_exp_timeout_timer)
		_exp_timeout_timer.timeout.connect(_flush_experiment_callbacks)
		_exp_timeout_timer.start()


func _flush_experiment_callbacks() -> void:
	if _exp_timeout_timer != null and is_instance_valid(_exp_timeout_timer):
		_exp_timeout_timer.queue_free()
		_exp_timeout_timer = null
	if _experiment_ready_callbacks.is_empty():
		return
	var cbs := _experiment_ready_callbacks.duplicate()
	_experiment_ready_callbacks.clear()
	for cb in cbs:
		if cb.is_valid():
			cb.call()
	experiments_ready.emit(experiment_flags.duplicate())


func _hash_experiment_bucket(exp_name: String) -> int:
	var seed_str := "%d:%s" % [bucket, exp_name]
	var h: int = 0
	for i in range(seed_str.length()):
		var code: int = seed_str.unicode_at(i)
		h = ((h * 31) + code) & 0xFFFFFFFF
		if h >= 0x80000000:
			h -= 0x100000000
	return absi(h) % 100


func experiment(exp_name: String, default_or_pct: Variant = null, fallback_pct: Variant = null) -> bool:
	if not initialized:
		init()

	if experiment_flags.has(exp_name):
		return bool(experiment_flags[exp_name])
	if active_experiments.has(exp_name):
		return true

	var explicit_default := bool(default_or_pct) if default_or_pct is bool else false
	var pct_to_use: Variant = null
	if fallback_pct is int or fallback_pct is float:
		pct_to_use = clampf(float(fallback_pct), 0.0, 100.0)
	elif (default_or_pct is int or default_or_pct is float) and not (default_or_pct is bool):
		pct_to_use = clampf(float(default_or_pct), 0.0, 100.0)
	elif default_or_pct == null:
		pct_to_use = clampf(float(_settings.get("default_experiment_percentage", 50)), 0.0, 100.0)

	if not experiments_loaded and pct_to_use != null:
		var pct := float(pct_to_use)
		var bval := _hash_experiment_bucket(exp_name)
		var assigned := true if pct >= 100.0 else (false if pct <= 0.0 else (float(bval) < pct))

		experiment_flags[exp_name] = assigned
		if assigned and not active_experiments.has(exp_name):
			active_experiments.append(exp_name)

		if is_dev and not _experiment_warned.has(exp_name):
			_experiment_warned[exp_name] = true
			_log("info", ">> LOGLUDO: experiment(\"%s\") assigned locally at %d%% default (%s) while awaiting server flags." % [exp_name, roundi(pct), "experiment/true" if assigned else "control/false"])
		return assigned

	if not experiments_loaded and is_dev and not _experiment_warned.has(exp_name):
		_experiment_warned[exp_name] = true
		_log("info", ">> LOGLUDO WARNING: experiment(\"%s\") called before server experiments loaded; returning default (%s)." % [exp_name, str(explicit_default)])

	return explicit_default


func _clamp_sample_rate(rate: Variant) -> float:
	var num := float(rate)
	if is_nan(num) or is_inf(num) or num <= 0.0:
		return 1.0
	if num > 1.0:
		return 1.0
	return maxf(0.001, roundf(num * 10000.0) / 10000.0)


func _hash_session_to_unit(sid: String) -> float:
	var h: int = 2166136261
	for i in range(sid.length()):
		h = ((h ^ sid.unicode_at(i)) * 16777619) & 0xFFFFFFFF
	return float(h) / 4294967296.0


func _lock_session_sampling() -> void:
	_session_sample_rate = _configured_sample_rate
	_is_session_sampled = _session_sample_rate >= 1.0 or _hash_session_to_unit(session_id) < _session_sample_rate


func _load_cached_config() -> void:
	var raw := _read_text_file(_storage_path("config"))
	if raw.is_empty():
		return
	var parsed = JSON.parse_string(raw)
	if parsed is Dictionary and parsed.has("sample_rate"):
		_configured_sample_rate = _clamp_sample_rate(parsed.get("sample_rate", 1.0))


func _save_cached_config(rate: float) -> void:
	var clamped := _clamp_sample_rate(rate)
	_configured_sample_rate = clamped
	_write_text_file(_storage_path("config"), JSON.stringify({"sample_rate": clamped}))


func fetch_config() -> void:
	var gid := str(_settings.get("game_id", ""))
	if not _is_valid_game_id(gid):
		return
	if _config_http == null or _config_http.get_http_client_status() != HTTPClient.STATUS_DISCONNECTED:
		return
	var base_url := str(_settings.get("api_url", DEFAULT_API_URL)).trim_suffix("/")
	var url := "%s/config?game_id=%s" % [base_url, gid.uri_encode()]
	_config_http.request(url, PackedStringArray(), HTTPClient.METHOD_GET)


func _on_config_request_completed(result: int, response_code: int, _headers: PackedStringArray, body: PackedByteArray) -> void:
	if result == HTTPRequest.RESULT_SUCCESS and response_code >= 200 and response_code < 300:
		var text := body.get_string_from_utf8()
		var parsed = JSON.parse_string(text)
		if parsed is Dictionary and parsed.has("sample_rate"):
			_save_cached_config(_clamp_sample_rate(parsed.get("sample_rate", 1.0)))


func fetch_experiments() -> void:
	var gid := str(_settings.get("game_id", ""))
	if not _is_valid_game_id(gid):
		experiments_loaded = true
		_flush_experiment_callbacks()
		return
	if _experiments_http == null or _experiments_http.get_http_client_status() != HTTPClient.STATUS_DISCONNECTED:
		return

	var base_url := str(_settings.get("api_url", DEFAULT_API_URL)).trim_suffix("/")
	var url := "%s/experiments?game_id=%s&bucket=%d" % [base_url, gid.uri_encode(), bucket]
	var err := _experiments_http.request(url, PackedStringArray(), HTTPClient.METHOD_GET)
	if err != OK:
		experiments_loaded = true
		_flush_experiment_callbacks()


func _load_cached_experiments() -> void:
	var raw := _read_text_file(_storage_path("experiments"))
	if raw.is_empty():
		return
	var parsed = JSON.parse_string(raw)
	if parsed is Dictionary:
		var d: Dictionary = parsed
		if d.get("experiments") is Array:
			active_experiments.clear()
			for e in d["experiments"]:
				active_experiments.append(str(e))
		if d.get("flags") is Dictionary:
			experiment_flags = d["flags"].duplicate(true)
		experiments_loaded = true


func _on_experiments_request_completed(result: int, response_code: int, _headers: PackedStringArray, body: PackedByteArray) -> void:
	if result == HTTPRequest.RESULT_SUCCESS and response_code >= 200 and response_code < 300:
		var text := body.get_string_from_utf8()
		var parsed = JSON.parse_string(text)
		if parsed is Dictionary and bool(parsed.get("success", false)):
			if parsed.get("experiments") is Array:
				active_experiments.clear()
				for e in parsed["experiments"]:
					active_experiments.append(str(e))
			if parsed.get("flags") is Dictionary:
				experiment_flags = parsed["flags"].duplicate(true)

			# Retroactively tag buffered events waiting for flags
			for ev in _event_buffer:
				if ev is Dictionary and ev.get("payload") is Dictionary:
					var pl: Dictionary = ev["payload"]
					if not active_experiments.is_empty() and not pl.has("experiments"):
						pl["experiments"] = active_experiments.duplicate()
					if not experiment_flags.is_empty() and not pl.has("experiment_flags"):
						pl["experiment_flags"] = experiment_flags.duplicate(true)

			_write_text_file(_storage_path("experiments"), text)
			_log("info", ">> LOGLUDO: Experiments loaded (%d active)" % active_experiments.size())

	experiments_loaded = true
	_flush_experiment_callbacks()


func _attach_experiment_context(payload: Dictionary) -> void:
	if not active_experiments.is_empty() and not payload.has("experiments"):
		payload["experiments"] = active_experiments.duplicate()
	if not experiment_flags.is_empty() and not payload.has("experiment_flags"):
		payload["experiment_flags"] = experiment_flags.duplicate(true)


# ==============================================================================
# SCENELYTICS: PATH TRACKING, CAUSAL LINKS, & RDP MINIFICATION
# ==============================================================================

func _node_key(target: Variant) -> String:
	if target is Node:
		return str((target as Node).get_instance_id())
	return str(target)


func _extract_node_coords(target: Variant, plane_override: String = "") -> Variant:
	if not (target is Node) or not is_instance_valid(target):
		return null
	var node := target as Node
	if node is Node2D:
		var pos2: Vector2 = (node as Node2D).global_position
		return Vector2(pos2.x, pos2.y)
	if node is Control:
		var pos_ctrl: Vector2 = (node as Control).global_position
		return Vector2(pos_ctrl.x, pos_ctrl.y)
	if node is Node3D:
		var pos3: Vector3 = (node as Node3D).global_position
		var p := plane_override if not plane_override.is_empty() else str(_settings.get("plane_3d", "xz"))
		if p == "xy":
			return Vector2(pos3.x, pos3.y)
		return Vector2(pos3.x, pos3.z)
	return null


## Track a 3D spatial telemetry point (right-handed Y-up canonical).
## Session IDs remain strictly ephemeral and in-memory per run.
func track_3d(
	event_name: String,
	pos: Vector3,
	look_dir: Vector3 = Vector3.ZERO,
	metadata: Dictionary = {}
) -> void:
	var scene_payload: Dictionary = metadata.duplicate()
	scene_payload["dimension"] = "3d"
	scene_payload["coord_system"] = "rh_y_up"
	scene_payload["scene_name"] = scene_payload.get("scene_name", _current_scene_name)
	scene_payload["x"] = snappedf(pos.x, 0.001)
	scene_payload["y"] = snappedf(pos.y, 0.001)
	scene_payload["z"] = snappedf(pos.z, 0.001)
	if look_dir.length_squared() > 0.0001:
		var n := look_dir.normalized()
		scene_payload["look_dir"] = [snappedf(n.x, 0.001), snappedf(n.y, 0.001), snappedf(n.z, 0.001)]
	track(event_name, {"action": event_name, "scenelytics": scene_payload})


## Set active UI screen/overlay context and clear per-screen impression deduplication.
func enter_ui_screen(screen_name: String) -> void:
	var clean: String = screen_name.strip_edges()
	if clean.is_empty():
		return
	_current_ui_screen = clean
	_ui_screen_visits[clean] = int(_ui_screen_visits.get(clean, 0)) + 1
	var prefix: String = clean + "::"
	var to_remove: Array[String] = []
	for k in _ui_impressions_sent.keys():
		if str(k).begins_with(prefix):
			to_remove.append(str(k))
	for k in to_remove:
		_ui_impressions_sent.erase(k)


func exit_ui_screen(screen_name: String = "") -> void:
	if screen_name.is_empty() or _current_ui_screen == screen_name.strip_edges():
		_current_ui_screen = ""


## Track an element-relative UI interaction using normalized (u, v) coordinates.
## (0, 0) = top-left, (0.5, 0.5) = center, (1, 1) = bottom-right; outside [0..1] = near-miss.
func track_ui(element_id: String, options: Dictionary = {}) -> void:
	var clean_id: String = element_id.strip_edges()
	if clean_id.is_empty():
		return
	if not initialized:
		init()

	var raw_screen: String = str(options.get("ui_screen", options.get("screen_name", "")))
	var ui_screen: String = raw_screen.strip_edges() if not raw_screen.strip_edges().is_empty() else (
		_current_ui_screen if not _current_ui_screen.is_empty() else _current_scene_name
	)

	var vp_size := Vector2.ZERO
	var vp := get_viewport()
	if vp != null:
		vp_size = vp.get_visible_rect().size
	var vp_w: float = float(options.get("viewport_w", vp_size.x))
	var vp_h: float = float(options.get("viewport_h", vp_size.y))

	var has_rect: bool = false
	var rect := Rect2()
	if options.has("rect") and options["rect"] is Rect2:
		rect = options["rect"]
		has_rect = rect.size.x > 0.0 and rect.size.y > 0.0

	var has_uv: bool = options.has("u") and options.has("v")
	var u: float = float(options.get("u", 0.5)) if has_uv else 0.5
	var v: float = float(options.get("v", 0.5)) if has_uv else 0.5
	var has_offset: bool = false
	var offset_x: float = 0.0
	var offset_y: float = 0.0

	if has_rect and options.has("position") and options["position"] is Vector2:
		var pos: Vector2 = options["position"]
		offset_x = pos.x - rect.position.x
		offset_y = pos.y - rect.position.y
		has_offset = true
		if not has_uv:
			u = offset_x / rect.size.x
			v = offset_y / rect.size.y
			has_uv = true

	if has_uv:
		u = clampf(snappedf(u, 0.0001), -1.5, 2.5)
		v = clampf(snappedf(v, 0.0001), -1.5, 2.5)

	var inside_bounds: bool = (not has_uv) or (u >= 0.0 and u <= 1.0 and v >= 0.0 and v <= 1.0)
	var interaction: String = str(options.get("interaction", "click" if inside_bounds else "miss")).to_lower()
	var is_hit: bool = bool(options.get("hit", interaction != "miss" and inside_bounds))
	if interaction == "miss":
		is_hit = false

	# Automatic rage-click detection (3+ hits within 800ms)
	var click_count: int = 0
	if is_hit and (interaction == "click" or interaction == "tap"):
		var now_ms: int = Time.get_ticks_msec()
		var hkey: String = ui_screen + "::" + clean_id
		var kept: Array[int] = []
		if _ui_click_history.has(hkey):
			var prev: Array = _ui_click_history[hkey]
			for ts_val in prev:
				var ts: int = int(ts_val)
				if now_ms - ts <= 800:
					kept.append(ts)
		kept.append(now_ms)
		_ui_click_history[hkey] = kept
		if kept.size() >= 3:
			interaction = "rage_click"
			click_count = kept.size()

	var input_type: String = str(options.get("input_type", "")).to_lower()
	if input_type.is_empty():
		if interaction == "tap":
			input_type = "touch"
		elif OS.has_feature("mobile"):
			input_type = "touch"
		else:
			input_type = "mouse"

	var scene_payload: Dictionary = {
		"dimension": "ui",
		"ui_screen": ui_screen,
		"element_id": clean_id,
		"element_type": str(options.get("element_type", "button")),
		"interaction": interaction,
		"input_type": input_type,
		"hit": is_hit,
	}

	var label: String = str(options.get("label", ""))
	if not label.is_empty():
		scene_payload["element_label"] = label.left(64)
	if has_uv:
		scene_payload["u"] = u
		scene_payload["v"] = v
	if has_offset:
		scene_payload["offset_x"] = snappedf(offset_x, 0.1)
		scene_payload["offset_y"] = snappedf(offset_y, 0.1)
	if has_rect:
		scene_payload["element_w"] = snappedf(rect.size.x, 0.1)
		scene_payload["element_h"] = snappedf(rect.size.y, 0.1)
		if vp_w > 0.0 and vp_h > 0.0:
			scene_payload["element_rect"] = {
				"x": snappedf(rect.position.x / vp_w, 0.0001),
				"y": snappedf(rect.position.y / vp_h, 0.0001),
				"w": snappedf(rect.size.x / vp_w, 0.0001),
				"h": snappedf(rect.size.y / vp_h, 0.0001),
				"normalized": true,
			}
	if vp_w > 0.0:
		scene_payload["viewport_w"] = int(round(vp_w))
	if vp_h > 0.0:
		scene_payload["viewport_h"] = int(round(vp_h))
	if options.has("hover_ms"):
		scene_payload["hover_ms"] = int(max(0, int(options["hover_ms"])))
	if click_count > 0:
		scene_payload["click_count"] = click_count
	if options.has("outcome"):
		scene_payload["outcome"] = str(options["outcome"])
	if options.has("visit"):
		scene_payload["visit"] = int(options["visit"])

	send_event("gameplay", {
		"action": "ui_" + interaction,
		"scene_name": ui_screen,
		"scenelytics": scene_payload,
	})


## Track an interaction directly on a Godot Control node using its global rect.
func track_ui_control(
	control: Control,
	element_id: String = "",
	input_event: InputEvent = null,
	interaction: String = "click",
	options: Dictionary = {}
) -> void:
	if not is_instance_valid(control):
		return
	var el_id: String = element_id.strip_edges() if not element_id.strip_edges().is_empty() else str(control.name)
	var opts: Dictionary = options.duplicate()
	var rect: Rect2 = control.get_global_rect()
	opts["rect"] = rect
	opts["interaction"] = interaction

	if input_event is InputEventMouseButton:
		var mb: InputEventMouseButton = input_event
		opts["position"] = mb.global_position
		opts["input_type"] = "mouse"
	elif input_event is InputEventScreenTouch:
		var st: InputEventScreenTouch = input_event
		opts["position"] = st.position
		opts["input_type"] = "touch"
		if interaction == "click":
			opts["interaction"] = "tap"
	elif not opts.has("position"):
		opts["position"] = control.get_global_mouse_position()

	if not opts.has("label") and control is Button:
		var btn_text: String = (control as Button).text.strip_edges()
		if not btn_text.is_empty():
			opts["label"] = btn_text

	track_ui(el_id, opts)


## Deduplicated UI element impression (once per screen visit) for CTR & underutilization analysis.
func track_ui_impression(element_id: String, options: Dictionary = {}) -> void:
	var clean_id: String = element_id.strip_edges()
	if clean_id.is_empty():
		return
	var raw_screen: String = str(options.get("ui_screen", options.get("screen_name", "")))
	var ui_screen: String = raw_screen.strip_edges() if not raw_screen.strip_edges().is_empty() else (
		_current_ui_screen if not _current_ui_screen.is_empty() else _current_scene_name
	)
	var dedup_key: String = ui_screen + "::" + clean_id
	if not bool(options.get("force", false)) and _ui_impressions_sent.has(dedup_key):
		return
	_ui_impressions_sent[dedup_key] = true
	var opts: Dictionary = options.duplicate()
	opts["ui_screen"] = ui_screen
	opts["interaction"] = "impression"
	opts["hit"] = true
	opts["visit"] = int(_ui_screen_visits.get(ui_screen, 1))
	track_ui(clean_id, opts)


## Auto-wire a Godot BaseButton for impression, hover dwell, press offset, and rage-click tracking.
func bind_ui_button(button: BaseButton, element_id: String = "", screen_name: String = "") -> void:
	if not is_instance_valid(button):
		return
	var el_id: String = element_id.strip_edges() if not element_id.strip_edges().is_empty() else str(button.name)
	var hover_key: int = button.get_instance_id()
	var imp_opts: Dictionary = {"rect": button.get_global_rect()}
	if not screen_name.is_empty():
		imp_opts["ui_screen"] = screen_name
	if button is Button:
		var txt: String = (button as Button).text.strip_edges()
		if not txt.is_empty():
			imp_opts["label"] = txt
	track_ui_impression(el_id, imp_opts)

	button.mouse_entered.connect(func() -> void:
		_ui_hover_started_ms[hover_key] = Time.get_ticks_msec()
	)
	button.mouse_exited.connect(func() -> void:
		_ui_hover_started_ms.erase(hover_key)
	)
	button.button_down.connect(func() -> void:
		var extra: Dictionary = {}
		if not screen_name.is_empty():
			extra["ui_screen"] = screen_name
		if _ui_hover_started_ms.has(hover_key):
			extra["hover_ms"] = Time.get_ticks_msec() - int(_ui_hover_started_ms[hover_key])
			_ui_hover_started_ms.erase(hover_key)
		track_ui_control(button, el_id, null, "click", extra)
	)


## Detect a near-miss click/tap just outside the closest Control in `controls`.
func track_ui_miss(
	screen_name: String,
	pointer_pos: Vector2,
	controls: Array,
	max_margin: float = 0.5,
	input_type: String = "mouse"
) -> void:
	var best_ctrl: Control = null
	var best_dist: float = INF
	for item in controls:
		if not (item is Control) or not is_instance_valid(item):
			continue
		var c: Control = item
		if not c.visible:
			continue
		var r: Rect2 = c.get_global_rect()
		if r.size.x <= 0.0 or r.size.y <= 0.0:
			continue
		if r.has_point(pointer_pos):
			return
		var dx: float = 0.0
		if pointer_pos.x < r.position.x:
			dx = r.position.x - pointer_pos.x
		elif pointer_pos.x > r.end.x:
			dx = pointer_pos.x - r.end.x
		var dy: float = 0.0
		if pointer_pos.y < r.position.y:
			dy = r.position.y - pointer_pos.y
		elif pointer_pos.y > r.end.y:
			dy = pointer_pos.y - r.end.y
		var nx: float = dx / r.size.x
		var ny: float = dy / r.size.y
		if nx <= max_margin and ny <= max_margin:
			var dist: float = sqrt(nx * nx + ny * ny)
			if dist < best_dist:
				best_dist = dist
				best_ctrl = c
	if best_ctrl != null:
		track_ui(str(best_ctrl.name), {
			"ui_screen": screen_name,
			"rect": best_ctrl.get_global_rect(),
			"position": pointer_pos,
			"interaction": "miss",
			"input_type": input_type,
			"hit": false,
		})


func track_path(target: Node, max_length: int = 60, plane: String = "") -> void:
	if not is_instance_valid(target):
		return
	if not initialized:
		init()

	var key := _node_key(target)
	var chosen_plane := plane if not plane.is_empty() else str(_settings.get("plane_3d", "xz"))

	if _tracked_paths.has(key):
		var existing: Dictionary = _tracked_paths[key]
		existing["max_len"] = maxi(2, max_length)
		if not plane.is_empty():
			existing["plane"] = chosen_plane

		if _path_call_tracker.has(key):
			var pt: Dictionary = _path_call_tracker[key]
			var df := _frame - int(pt["last_frame"])
			if df >= 1 and df <= 2:
				pt["consec"] = int(pt["consec"]) + 1
			elif df > 2:
				pt["consec"] = 1
			pt["last_frame"] = _frame
			var now_ms := Time.get_ticks_msec()
			if int(pt["consec"]) >= 4 and (now_ms - int(pt["warned_ms"])) >= 10000:
				pt["warned_ms"] = now_ms
				_log("errors", ">> LOGLUDO WARNING: LogLudo.track_path() is being called every frame (likely in _process). Call it once in _ready() instead.")
		else:
			_path_call_tracker[key] = {"last_frame": _frame, "consec": 1, "warned_ms": -99999}
		return

	_tracked_paths[key] = {
		"node_ref": weakref(target),
		"path": [],
		"max_len": maxi(2, max_length),
		"plane": chosen_plane,
		"dead_frames": 0,
		"last_x": null,
		"last_y": null,
	}


func sample_path(key: String, x: float, y: float, max_length: int = 60) -> void:
	if key.is_empty():
		return
	if not initialized:
		init()
	if not _tracked_paths.has(key):
		_tracked_paths[key] = {
			"node_ref": null,
			"path": [],
			"max_len": maxi(2, max_length),
			"plane": "2d",
			"dead_frames": 0,
			"last_x": null,
			"last_y": null,
		}
	var tr: Dictionary = _tracked_paths[key]
	tr["max_len"] = maxi(2, max_length)
	_append_path_point(tr, x, y)


func stop_tracking_path(target: Variant) -> void:
	var key := _node_key(target)
	_tracked_paths.erase(key)
	_path_call_tracker.erase(key)


func _append_path_point(tr: Dictionary, raw_x: float, raw_y: float) -> void:
	var rx := snappedf(raw_x, 0.01)
	var ry := snappedf(raw_y, 0.01)
	var lx = tr.get("last_x", null)
	var ly = tr.get("last_y", null)
	if lx == null or ly == null or absf(rx - float(lx)) >= 0.75 or absf(ry - float(ly)) >= 0.75:
		tr["last_x"] = rx
		tr["last_y"] = ry
		var pts: Array = tr["path"]
		pts.append([rx, ry])
		var max_len := int(tr.get("max_len", 60))
		if pts.size() >= max_len * 2:
			tr["path"] = pts.slice(pts.size() - max_len)


func _sample_tracked_paths() -> void:
	if _tracked_paths.is_empty():
		return
	var keys := _tracked_paths.keys()
	for k in keys:
		var tr: Dictionary = _tracked_paths[k]
		var nref = tr.get("node_ref", null)
		if nref == null:
			continue # Primitive sample_path key
		if nref is WeakRef:
			var node = nref.get_ref()
			if is_instance_valid(node):
				tr["dead_frames"] = 0
				var coords = _extract_node_coords(node, str(tr.get("plane", "xz")))
				if coords is Vector2:
					_append_path_point(tr, (coords as Vector2).x, (coords as Vector2).y)
			else:
				tr["dead_frames"] = int(tr.get("dead_frames", 0)) + 1
				if int(tr["dead_frames"]) > 120:
					_tracked_paths.erase(k)


func _fmt_coord(val: float) -> String:
	var t := roundi(val * 10.0)
	if t == 0:
		return "0"
	var neg := t < 0
	var abs_t := absi(t)
	var whole := abs_t / 10
	var frac := abs_t % 10
	var s := str(whole) if frac == 0 else ("%d.%d" % [whole, frac])
	return ("-" + s) if neg else s


func minify_path(raw_path: Array, cur_x: Variant = null, cur_y: Variant = null, max_points: int = 0) -> String:
	var raw_len := raw_path.size()
	var start_idx := (raw_len - max_points) if (max_points > 0 and raw_len > max_points) else 0
	var px_arr: Array[float] = []
	var py_arr: Array[float] = []
	var last_x := 0.0
	var last_y := 0.0

	for i in range(start_idx, raw_len):
		var p = raw_path[i]
		if not (p is Array) or p.size() < 2:
			continue
		var px := float(p[0])
		var py := float(p[1])
		if px_arr.is_empty() or absf(px - last_x) >= 0.75 or absf(py - last_y) >= 0.75:
			px_arr.append(px)
			py_arr.append(py)
			last_x = px
			last_y = py

	if cur_x != null and cur_y != null:
		var cx := float(cur_x)
		var cy := float(cur_y)
		if px_arr.is_empty() or absf(cx - last_x) >= 0.75 or absf(cy - last_y) >= 0.75:
			px_arr.append(cx)
			py_arr.append(cy)

	var n := px_arr.size()
	if n < 2:
		return ""

	# Iterative Ramer-Douglas-Peucker simplification (1.5px tolerance)
	var keep: Array[bool] = []
	keep.resize(n)
	keep.fill(false)
	keep[0] = true
	keep[n - 1] = true

	if n > 2:
		var stack: Array[Array] = [[0, n - 1]]
		var eps_sq := 2.25
		while not stack.is_empty():
			var seg: Array = stack.pop_back()
			var i0 := int(seg[0])
			var i1 := int(seg[1])
			if i1 - i0 <= 1:
				continue
			var x0 := px_arr[i0]
			var y0 := py_arr[i0]
			var x1 := px_arr[i1]
			var y1 := py_arr[i1]
			var dx := x1 - x0
			var dy := y1 - y0
			var len_sq := dx * dx + dy * dy
			var max_d_sq := -1.0
			var max_idx := -1
			for j in range(i0 + 1, i1):
				var qx := px_arr[j]
				var qy := py_arr[j]
				var d_sq: float
				if len_sq <= 0.0001:
					var ox := qx - x0
					var oy := qy - y0
					d_sq = ox * ox + oy * oy
				else:
					var t := clampf(((qx - x0) * dx + (qy - y0) * dy) / len_sq, 0.0, 1.0)
					var ox := qx - (x0 + t * dx)
					var oy := qy - (y0 + t * dy)
					d_sq = ox * ox + oy * oy
				if d_sq > max_d_sq:
					max_d_sq = d_sq
					max_idx = j
			if max_d_sq > eps_sq and max_idx != -1:
				keep[max_idx] = true
				stack.append([i0, max_idx])
				stack.append([max_idx, i1])

	var parts := PackedStringArray()
	for k in range(n):
		if keep[k]:
			parts.append("%s,%s" % [_fmt_coord(px_arr[k]), _fmt_coord(py_arr[k])])
	return ";".join(parts)


func start_link(scope: String = "default") -> String:
	_link_seq += 1
	var key := scope.strip_edges()
	if key.is_empty():
		key = "default"
	var prefix := "l" if key == "default" else key
	var link_id := "%s_%d" % [prefix, _link_seq]
	_active_links[key] = link_id
	return link_id


func get_link(scope: String = "default") -> Variant:
	var key := scope.strip_edges()
	if key.is_empty():
		key = "default"
	return _active_links.get(key, null)


func clear_link(scope: String = "default") -> void:
	var key := scope.strip_edges()
	if key.is_empty():
		key = "default"
	_active_links.erase(key)


# ==============================================================================
# TELEMETRY INGESTION, SPAM GUARD, DEDUP, & BATCH FLUSHING
# ==============================================================================

func _purge_unflushed_spam(event_name: String, action_str: String) -> void:
	var locked := _pending_batch_count if _is_flushing else 0
	for i in range(_event_buffer.size() - 1, locked - 1, -1):
		var ev: Dictionary = _event_buffer[i]
		if str(ev.get("event_name", "")) == event_name:
			var pl = ev.get("payload", {})
			var ev_act := str(pl.get("action", "")) if pl is Dictionary else ""
			if ev_act == action_str:
				_event_buffer.remove_at(i)
				if i < _buffer_raws.size():
					_buffer_raws.remove_at(i)
				_offline_dirty = true


func _check_step_spam(event_name: String, action_str: String, is_exempt: bool) -> bool:
	if is_exempt:
		return false

	var now_ms := Time.get_ticks_msec()
	if _spam_tracker.size() > 64:
		for sk in _spam_tracker.keys():
			var srec: Dictionary = _spam_tracker[sk]
			if (now_ms - int(srec["win_start"])) > 10000 and now_ms >= int(srec["blocked_until"]):
				_spam_tracker.erase(sk)

	var sig := "%s|%s" % [event_name, action_str]
	var rec: Dictionary
	if _spam_tracker.has(sig):
		rec = _spam_tracker[sig]
		var df := _frame - int(rec["last_frame"])
		if df >= 1 and df <= 2:
			rec["consec_frames"] = int(rec["consec_frames"]) + 1
		elif df > 2:
			rec["consec_frames"] = 1
		rec["last_frame"] = _frame

		if (now_ms - int(rec["win_start"])) >= 1000:
			rec["win_start"] = now_ms
			rec["win_count"] = 1
		else:
			rec["win_count"] = int(rec["win_count"]) + 1
	else:
		rec = {
			"last_frame": _frame,
			"consec_frames": 1,
			"win_start": now_ms,
			"win_count": 1,
			"warned_ms": -99999,
			"blocked_until": 0,
		}
		_spam_tracker[sig] = rec

	var is_loop_spam := (int(rec["consec_frames"]) >= 4) or (int(rec["win_count"]) > 12 and int(rec["consec_frames"]) >= 3) or (now_ms < int(rec["blocked_until"]))
	if is_loop_spam:
		rec["blocked_until"] = now_ms + 2000
		_purge_unflushed_spam(event_name, action_str)
		if (now_ms - int(rec["warned_ms"])) >= 10000:
			rec["warned_ms"] = now_ms
			var label := ("%s / %s" % [event_name, action_str]) if not action_str.is_empty() else event_name
			_log("errors", ">> LOGLUDO WARNING: Event '%s' is being called repeatedly every frame (likely in _process). Blocked to prevent spam & wasted quota. Move it out of _process or use LogLudo.aggregate_add()." % label)
		return true
	return false


func send_event(event_name: String, payload: Dictionary = {}) -> void:
	if not initialized:
		init()

	if not ALLOWED_CATEGORIES.has(event_name):
		_log("errors", ">> LOGLUDO WARNING: Unknown event category '%s'. Allowed categories: session_start, session_end, error, progression, monetization, gameplay, design, performance." % event_name)
		return

	var is_critical_unsampled := (event_name == "error" or event_name == "monetization")
	if not is_critical_unsampled and not _is_session_sampled:
		return

	var p := _sanitize_dict(payload)
	var action_str := str(p.get("action", ""))
	if _playlytics != null and _playlytics.has_method("record_event"):
		_playlytics.record_event(action_str if not action_str.is_empty() else event_name, event_name)
	var is_funnel := bool(p.get("funnel_once", false))
	var is_lifecycle := (event_name == "session_start" or event_name == "session_end")
	var is_critical := is_lifecycle or event_name == "error" or event_name == "monetization" or is_funnel

	# 1. Loop / _process spam guard
	if _check_step_spam(event_name, action_str, is_lifecycle or is_funnel):
		return

	# 2. Global rate limiting (20/sec for non-critical events)
	var now_ms := Time.get_ticks_msec()
	var cur_sec := now_ms / 1000
	if cur_sec != _last_event_second:
		_last_event_second = cur_sec
		_events_this_second = 0
	_events_this_second += 1

	if _events_this_second > 20 and not is_critical:
		if (now_ms - _rate_warned_ms) >= 5000:
			_rate_warned_ms = now_ms
			_log("errors", ">> LOGLUDO WARNING: Event rate limit (>20/sec) exceeded while logging '%s'. Dropping excess events." % event_name)
		return

	if _event_buffer.size() >= (MAX_OFFLINE_EVENTS if is_critical else 150):
		return

	# 3. Spatial & Scenelytics normalization
	var track_target = p.get("track_id", null)
	if track_target == null and p.get("scenelytics") is Dictionary:
		track_target = (p["scenelytics"] as Dictionary).get("track_id", null)

	# Allow passing position: Vector2 / Vector3 directly in payload or scenelytics
	if p.get("position") is Vector2:
		var v2: Vector2 = p["position"]
		if not p.has("x"):
			p["x"] = v2.x
		if not p.has("y"):
			p["y"] = v2.y
		p.erase("position")
	elif p.get("position") is Vector3:
		var v3: Vector3 = p["position"]
		if str(p.get("dimension", "")) == "3d" or p.has("z"):
			if not p.has("x"):
				p["x"] = v3.x
			if not p.has("y"):
				p["y"] = v3.y
			if not p.has("z"):
				p["z"] = v3.z
			p["dimension"] = "3d"
		else:
			var plane := str(_settings.get("plane_3d", "xz"))
			if not p.has("x"):
				p["x"] = v3.x
			if not p.has("y"):
				p["y"] = v3.y if plane == "xy" else v3.z
		p.erase("position")

	var track_key := _node_key(track_target) if track_target != null else ""
	var track_exists := (track_target != null) and (is_instance_valid(track_target) or _tracked_paths.has(track_key))
	var has_coords := p.has("x") or p.has("y") or p.has("z") or p.has("endX") or p.has("endY") or p.has("link_id") or p.has("link_scope") or track_exists

	if has_coords and not (p.get("scenelytics") is Dictionary):
		p["scenelytics"] = {}

	if p.get("scenelytics") is Dictionary:
		var scene_dict: Dictionary = p["scenelytics"]
		for field in ["x", "y", "z", "dimension", "coord_system", "look_dir", "scene_name", "endX", "endY", "link_id", "link_scope"]:
			if p.has(field):
				if not scene_dict.has(field):
					scene_dict[field] = p[field]
				p.erase(field)

		if p.has("track_id"):
			p.erase("track_id")

		if scene_dict.has("link_scope"):
			var resolved = get_link(str(scene_dict["link_scope"]))
			if resolved != null and not scene_dict.has("link_id"):
				scene_dict["link_id"] = resolved
			scene_dict.erase("link_scope")

		if scene_dict.has("link_id"):
			var lid := str(scene_dict["link_id"]).strip_edges()
			if lid.is_empty() or scene_dict["link_id"] == null:
				scene_dict.erase("link_id")
			else:
				scene_dict["link_id"] = lid

		if track_target != null:
			var tcoords = _extract_node_coords(track_target)
			if tcoords is Vector2:
				if not scene_dict.has("x"):
					scene_dict["x"] = (tcoords as Vector2).x
				if not scene_dict.has("y"):
					scene_dict["y"] = (tcoords as Vector2).y
			elif _tracked_paths.has(track_key):
				var tr_entry: Dictionary = _tracked_paths[track_key]
				var tr_pts: Array = tr_entry.get("path", [])
				if not tr_pts.is_empty():
					var last_pt: Array = tr_pts[tr_pts.size() - 1]
					if not scene_dict.has("x"):
						scene_dict["x"] = last_pt[0]
					if not scene_dict.has("y"):
						scene_dict["y"] = last_pt[1]
			scene_dict.erase("track_id")

		for coord_key in ["x", "y", "endX", "endY"]:
			if scene_dict.has(coord_key) and (scene_dict[coord_key] is int or scene_dict[coord_key] is float):
				scene_dict[coord_key] = snappedf(float(scene_dict[coord_key]), 0.01)

		if not p.has("room_name") and not p.has("scene_name"):
			p["room_name"] = _current_scene_name
		elif not p.has("room_name") and p.has("scene_name"):
			p["room_name"] = p["scene_name"]

	p["build_type"] = "run" if is_dev else "build"
	_attach_experiment_context(p)

	# 4. Canonical deduplication BEFORE attaching volatile recent_path breadcrumbs
	var dedup_str := JSON.stringify(p)
	var check_start := maxi(0, mini(_event_buffer.size(), _buffer_raws.size()) - 20)
	for i in range(mini(_event_buffer.size(), _buffer_raws.size()) - 1, check_start - 1, -1):
		if _buffer_raws[i] == dedup_str and str(_event_buffer[i].get("event_name", "")) == event_name:
			return

	var dedup_window := int(_settings.get("dedup_window_ms", 2000))
	var dedup_key := "%s|%s" % [event_name, dedup_str]
	for i in range(_recent_event_history.size() - 1, -1, -1):
		var entry: Dictionary = _recent_event_history[i]
		if (now_ms - int(entry["time"])) >= dedup_window:
			_recent_event_history.remove_at(i)
		elif str(entry["key"]) == dedup_key:
			entry["time"] = now_ms
			if is_dev and (now_ms - _dedup_warned_ms) >= 2000:
				_dedup_warned_ms = now_ms
				_log("info", ">> LOGLUDO: Suppressed duplicate event '%s' within %dms dedup window." % [event_name, dedup_window])
			return

	_recent_event_history.append({"key": dedup_key, "time": now_ms})
	if _recent_event_history.size() > _dedup_history_limit:
		_recent_event_history.remove_at(0)

	# 5. Attach minified recent_path only after dedup passes
	if p.get("scenelytics") is Dictionary and track_target != null and _tracked_paths.has(track_key):
		var scene_obj: Dictionary = p["scenelytics"]
		var tr: Dictionary = _tracked_paths[track_key]
		var cx = scene_obj.get("x", null)
		var cy = scene_obj.get("y", null)
		var minified := minify_path(tr.get("path", []), cx, cy, int(tr.get("max_len", 60)))
		if not minified.is_empty():
			scene_obj["recent_path"] = minified

	var envelope := {
		"game_id": str(_settings.get("game_id", "")),
		"game_version": str(_settings.get("game_version", "1.0.0")),
		"session_id": session_id,
		"event_name": event_name,
		"sample_rate": 1.0 if is_critical_unsampled else _session_sample_rate,
		"payload": p,
	}
	_event_buffer.append(envelope)
	_buffer_raws.append(dedup_str)
	_offline_dirty = true

	if bool(_settings.get("auto_flush", true)):
		var batch_limit := int(_settings.get("batch_limit", 10))
		var flush_now := is_dev or (is_web and is_critical) or (_event_buffer.size() >= batch_limit)
		if flush_now and not _is_flushing and now_ms >= _retry_after_ms:
			flush(false)


func _sanitize_dict(src: Dictionary) -> Dictionary:
	var out := {}
	for k in src.keys():
		var v = src[k]
		if v is Dictionary:
			out[str(k)] = _sanitize_dict(v)
		elif v is Array:
			var arr := []
			for item in v:
				arr.append(_sanitize_value(item))
			out[str(k)] = arr
		else:
			out[str(k)] = _sanitize_value(v)
	return out


func _sanitize_value(v: Variant) -> Variant:
	if v is Object and not is_instance_valid(v):
		return null
	if v is Vector2:
		var v2: Vector2 = v
		return {"x": snappedf(v2.x, 0.01), "y": snappedf(v2.y, 0.01)}
	if v is Vector3:
		var v3: Vector3 = v
		return {"x": snappedf(v3.x, 0.01), "y": snappedf(v3.y, 0.01), "z": snappedf(v3.z, 0.01)}
	if v is Color:
		return "#" + (v as Color).to_html()
	if v is Dictionary:
		return _sanitize_dict(v)
	return v


func flush(force: bool = false) -> void:
	if not initialized:
		init()
	var gid := str(_settings.get("game_id", ""))
	if not _is_valid_game_id(gid):
		if not _game_id_warned:
			_game_id_warned = true
			_log("errors", ">> LOGLUDO WARNING: Skipping flush because game_id is not configured.")
		return

	if _event_buffer.is_empty():
		return

	if _is_flushing:
		_flush_queued = true
		if force:
			_flush_queued_force = true
		return

	var now_ms := Time.get_ticks_msec()
	if not force and now_ms < _retry_after_ms:
		return

	if _telemetry_http == null or _telemetry_http.get_http_client_status() != HTTPClient.STATUS_DISCONNECTED:
		_flush_queued = true
		if force:
			_flush_queued_force = true
		return

	_flush_queued = false
	_flush_queued_force = false
	_last_flush_ms = now_ms

	var count := mini(_event_buffer.size(), MAX_BATCH_SIZE)
	var batch := _event_buffer.slice(0, count)
	_pending_batch_count = count
	_is_flushing = true

	var json := JSON.stringify(batch)
	_log("verbose", ">> LOGLUDO PACKET OUTBOUND: " + json)

	var headers := PackedStringArray(["Content-Type: application/json"])
	var url := str(_settings.get("api_url", DEFAULT_API_URL)).trim_suffix("/")
	var err := _telemetry_http.request(url, headers, HTTPClient.METHOD_POST, json)
	if err != OK:
		_mark_flush_failed()


func flush_events(force: bool = false) -> void:
	flush(force)


func _on_telemetry_request_completed(result: int, response_code: int, _headers: PackedStringArray, body: PackedByteArray) -> void:
	if result == HTTPRequest.RESULT_SUCCESS and response_code >= 200 and response_code < 300:
		var text := body.get_string_from_utf8()
		if not text.is_empty():
			var parsed = JSON.parse_string(text)
			if parsed is Dictionary and parsed.has("sample_rate"):
				_save_cached_config(_clamp_sample_rate(parsed.get("sample_rate", 1.0)))
		_log("info", ">> LOGLUDO: Batch Accepted! (%d)" % response_code)
		_clear_pending()
	elif result == HTTPRequest.RESULT_SUCCESS and response_code >= 400 and response_code < 500 and response_code != 429:
		_log("errors", ">> LOGLUDO: Permanent 4xx client error (%d). Discarding rejected batch to prevent retry storm." % response_code)
		_clear_pending()
	else:
		_log("errors", ">> LOGLUDO ERROR: HTTP %d (result=%d)" % [response_code, result])
		_mark_flush_failed()


func _mark_flush_failed() -> void:
	_pending_batch_count = 0
	_is_flushing = false
	_retry_backoff_ms = 2000 if _retry_backoff_ms <= 0 else mini(_retry_backoff_ms * 2, 30000)
	_retry_after_ms = Time.get_ticks_msec() + _retry_backoff_ms
	save_offline()


func _clear_pending() -> void:
	var del_count := mini(_pending_batch_count, _event_buffer.size())
	if del_count > 0:
		_event_buffer = _event_buffer.slice(del_count)
		var raw_del := mini(del_count, _buffer_raws.size())
		if raw_del > 0:
			_buffer_raws = _buffer_raws.slice(raw_del)
		_offline_dirty = true
	_pending_batch_count = 0
	_is_flushing = false
	_retry_after_ms = 0
	_retry_backoff_ms = 0
	save_offline()

	var batch_limit := int(_settings.get("batch_limit", 10))
	if _flush_queued or _event_buffer.size() >= batch_limit:
		var use_force := _flush_queued_force
		_flush_queued = false
		_flush_queued_force = false
		flush(use_force)


func _end_session(exit_state: String) -> void:
	if not initialized or _session_ended:
		return
	_session_ended = true

	var now_ms := Time.get_ticks_msec()
	var scene_elapsed_s := maxf(0.0, round(float(now_ms - _scene_enter_ms) / 100.0) / 10.0)
	if not _current_scene_name.is_empty():
		send_event("gameplay", {
			"action": "scene_exit",
			"room_name": _current_scene_name,
			"scene_name": _current_scene_name,
			"next_scene": "",
			"duration_seconds": scene_elapsed_s,
			"is_session_exit": true,
			"exit_state": exit_state,
		})

	var end_payload := {
		"duration_seconds": maxi(0, roundi(float(now_ms - _session_start_ms) / 1000.0)),
		"exit_state": exit_state,
		"last_scene": _current_scene_name if not _current_scene_name.is_empty() else "main",
	}
	var aggs := aggregate_get_all(true)
	for k in aggs.keys():
		end_payload[k] = aggs[k]

	send_event("session_end", end_payload)
	save_offline()
	flush(true)


# ==============================================================================
# SCENELYTICS: 2D TILED & 3D SCENE CAPTURE (DEV BUILDS)
# ==============================================================================

func _poll_capture_hotkeys() -> void:
	var require_mod := bool(_settings.get("capture_require_modifier", true))
	var mod_ok := (not require_mod) or (Input.is_key_pressed(KEY_CTRL) and Input.is_key_pressed(KEY_SHIFT))

	var f9_down := Input.is_key_pressed(KEY_F9)
	if f9_down and not _hotkey_f9_was_pressed and mod_ok:
		capture_scene()
	_hotkey_f9_was_pressed = f9_down

	var f10_down := Input.is_key_pressed(KEY_F10)
	if f10_down and not _hotkey_f10_was_pressed and mod_ok:
		capture_all_scenes()
	_hotkey_f10_was_pressed = f10_down


func capture_scene(scene_name_override: String = "") -> bool:
	if not is_dev:
		return false
	if not initialized:
		init()
	if _is_capturing:
		return false
	var gid := str(_settings.get("game_id", ""))
	if not _is_valid_game_id(gid):
		_log("errors", ">> LOGLUDO: Cannot capture scene before game_id is configured.")
		return false
	if DisplayServer.get_name() == "headless":
		_log("errors", ">> LOGLUDO: SceneLytics capture skipped in headless mode (no GPU renderer).")
		return false

	_capture_current_scene_async(scene_name_override)
	return true


func capture_room(scene_name_override: String = "") -> bool:
	return capture_scene(scene_name_override)


func capture_all_scenes() -> bool:
	if not is_dev:
		return false
	if not initialized:
		init()
	if _is_capturing:
		return false
	var gid := str(_settings.get("game_id", ""))
	if not _is_valid_game_id(gid):
		_log("errors", ">> LOGLUDO: Cannot capture scenes before game_id is configured.")
		return false
	if DisplayServer.get_name() == "headless":
		_log("errors", ">> LOGLUDO: SceneLytics capture tour skipped in headless mode.")
		return false

	var scenes := _discover_project_scenes()
	if scenes.is_empty():
		_log("info", ">> LOGLUDO: No .tscn scenes found under res:// for capture tour.")
		return false

	_log("info", ">> LOGLUDO: Starting SceneLytics full-game capture tour (%d scenes)..." % scenes.size())
	_capture_queue = {
		"game_id": gid,
		"active": true,
		"attempting_scene": scenes[0],
		"completed_scenes": [],
		"skipped_scenes": [],
		"remaining_scenes": scenes,
	}
	_save_capture_queue()
	_run_capture_tour_async()
	return true


func capture_all_rooms() -> bool:
	return capture_all_scenes()


func _resume_capture_tour_if_needed() -> void:
	if not is_dev or not bool(_capture_queue.get("active", false)):
		return
	var attempting := str(_capture_queue.get("attempting_scene", ""))
	if not attempting.is_empty():
		_mark_capture_scene_skipped(attempting)
	_run_capture_tour_async()


func _run_capture_tour_async() -> void:
	var tree := get_tree()
	if tree == null:
		return

	while bool(_capture_queue.get("active", false)):
		var next_scene := _get_next_uncaptured_scene()
		if next_scene.is_empty():
			break

		_capture_queue["attempting_scene"] = next_scene
		_save_capture_queue()
		_log("info", ">> LOGLUDO: Capturing scene '%s'..." % next_scene)

		var err := tree.change_scene_to_file(next_scene)
		if err != OK:
			_mark_capture_scene_skipped(next_scene)
			continue

		await tree.process_frame
		await tree.process_frame
		await tree.process_frame

		var ok := await _capture_current_scene_async("")
		if ok:
			_mark_capture_scene_completed(next_scene)
		else:
			_mark_capture_scene_skipped(next_scene)

	_capture_queue["active"] = false
	_capture_queue["attempting_scene"] = ""
	_save_capture_queue()

	var completed_cnt := (_capture_queue.get("completed_scenes", []) as Array).size()
	var skipped_cnt := (_capture_queue.get("skipped_scenes", []) as Array).size()
	_log("info", ">> LOGLUDO: SceneLytics capture tour complete (%d captured, %d skipped)." % [completed_cnt, skipped_cnt])

	# Wait briefly for in-flight capture uploads, then return to main scene
	var wait_frames := 0
	while _capture_active_requests > 0 and wait_frames < 180:
		await tree.process_frame
		wait_frames += 1

	var main_scene := str(ProjectSettings.get_setting("application/run/main_scene", ""))
	if not main_scene.is_empty() and ResourceLoader.exists(main_scene):
		tree.change_scene_to_file(main_scene)


func _capture_current_scene_async(scene_name_override: String) -> bool:
	var tree := get_tree()
	if tree == null or not is_instance_valid(tree.current_scene):
		return false

	_is_capturing = true
	var cur_scene := tree.current_scene
	var scene_name := scene_name_override.strip_edges()
	if scene_name.is_empty():
		scene_name = _extract_scene_name(cur_scene)

	var ok := false
	var has_cam_3d := get_viewport().get_camera_3d() != null
	var is_3d := has_cam_3d or (_scene_has_3d_content(cur_scene) and not _scene_has_2d_content(cur_scene))
	if is_3d:
		ok = await _capture_3d_scene(cur_scene, scene_name)
	else:
		ok = await _capture_2d_scene(cur_scene, scene_name)

	_is_capturing = false
	capture_completed.emit(scene_name, ok)
	return ok


func _scene_has_2d_content(root: Node) -> bool:
	var stack: Array[Node] = [root]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		if n is CanvasLayer:
			continue
		if n.is_class("TileMapLayer") or n.is_class("TileMap") or n is Sprite2D or n is AnimatedSprite2D or n is Polygon2D:
			return true
		for c in n.get_children():
			stack.append(c)
	return false


func _scene_has_3d_content(root: Node) -> bool:
	var stack: Array[Node] = [root]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		if n is VisualInstance3D or n is Camera3D:
			return true
		for c in n.get_children():
			stack.append(c)
	return false


func _expand_bounds_point(state: Dictionary, pt: Vector2) -> void:
	if not is_finite(pt.x) or not is_finite(pt.y):
		return
	if not bool(state["has"]):
		state["min"] = pt
		state["max"] = pt
		state["has"] = true
	else:
		var cur_min: Vector2 = state["min"]
		var cur_max: Vector2 = state["max"]
		state["min"] = Vector2(minf(cur_min.x, pt.x), minf(cur_min.y, pt.y))
		state["max"] = Vector2(maxf(cur_max.x, pt.x), maxf(cur_max.y, pt.y))


func _compute_2d_scene_bounds(root: Node) -> Rect2:
	var state := {
		"has": false,
		"min": Vector2(INF, INF),
		"max": Vector2(-INF, -INF),
	}

	var stack: Array[Node] = [root]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		if n is CanvasLayer:
			continue
		if n is CanvasItem and not (n as CanvasItem).visible:
			continue

		if n.is_class("TileMapLayer"):
			var used: Rect2i = n.call("get_used_rect")
			var ts = n.get("tile_set")
			if used.size.x > 0 and used.size.y > 0 and ts != null:
				var cell_sz := Vector2(ts.get("tile_size"))
				var xform: Transform2D = (n as Node2D).global_transform
				_expand_bounds_point(state, xform * (Vector2(used.position) * cell_sz))
				_expand_bounds_point(state, xform * (Vector2(used.end) * cell_sz))
		elif n.is_class("TileMap"):
			var used_tm: Rect2i = n.call("get_used_rect")
			var ts_tm = n.get("tile_set")
			if used_tm.size.x > 0 and used_tm.size.y > 0 and ts_tm != null:
				var cell_sz_tm := Vector2(ts_tm.get("tile_size"))
				var xform_tm: Transform2D = (n as Node2D).global_transform
				_expand_bounds_point(state, xform_tm * (Vector2(used_tm.position) * cell_sz_tm))
				_expand_bounds_point(state, xform_tm * (Vector2(used_tm.end) * cell_sz_tm))
		elif n is Sprite2D:
			var sp := n as Sprite2D
			if sp.texture != null:
				var r := sp.get_rect()
				var xf := sp.global_transform
				_expand_bounds_point(state, xf * r.position)
				_expand_bounds_point(state, xf * r.end)
		elif n is Polygon2D:
			var poly := n as Polygon2D
			var xf_p := poly.global_transform
			for pt in poly.polygon:
				_expand_bounds_point(state, xf_p * pt)
		elif n is Camera2D:
			var cam := n as Camera2D
			if cam.limit_left > -1000000 and cam.limit_right < 1000000 and cam.limit_top > -1000000 and cam.limit_bottom < 1000000:
				_expand_bounds_point(state, Vector2(cam.limit_left, cam.limit_top))
				_expand_bounds_point(state, Vector2(cam.limit_right, cam.limit_bottom))
		elif n is Node2D:
			var gp := (n as Node2D).global_position
			_expand_bounds_point(state, gp)

		for c in n.get_children():
			stack.append(c)

	var vp_rect := get_viewport().get_visible_rect()
	var min_pt: Vector2 = state["min"]
	var max_pt: Vector2 = state["max"]
	if not bool(state["has"]) or (max_pt.x - min_pt.x) < 32.0 or (max_pt.y - min_pt.y) < 32.0:
		return Rect2(Vector2.ZERO, vp_rect.size)

	# Pad slightly for edge sprites/colliders and clamp to safe GPU texture bounds
	min_pt -= Vector2(32.0, 32.0)
	max_pt += Vector2(32.0, 32.0)
	var size := max_pt - min_pt
	size.x = clampf(ceilf(size.x), 64.0, float(MAX_CAPTURE_DIM))
	size.y = clampf(ceilf(size.y), 64.0, float(MAX_CAPTURE_DIM))
	return Rect2(min_pt.floor(), size)


func _capture_2d_scene(cur_scene: Node, scene_name: String) -> bool:
	var tree := get_tree()
	var bounds := _compute_2d_scene_bounds(cur_scene)
	var tile_size := maxi(256, int(_settings.get("capture_tile_size", DEFAULT_TILE_SIZE)))
	var width := maxi(1, int(bounds.size.x))
	var height := maxi(1, int(bounds.size.y))
	var cols := maxi(1, ceili(float(width) / float(tile_size)))
	var rows := maxi(1, ceili(float(height) / float(tile_size)))

	_log("info", ">> LOGLUDO: Capturing 2D scene '%s' (%dx%d, %dx%d tiles)..." % [scene_name, width, height, cols, rows])

	for ty in range(rows):
		for tx in range(cols):
			var ox := tx * tile_size
			var oy := ty * tile_size
			var cw := mini(tile_size, width - ox)
			var ch := mini(tile_size, height - oy)

			var sub_vp := SubViewport.new()
			sub_vp.size = Vector2i(cw, ch)
			sub_vp.world_2d = tree.root.world_2d
			sub_vp.render_target_update_mode = SubViewport.UPDATE_ONCE
			sub_vp.transparent_bg = false
			sub_vp.canvas_transform = Transform2D(0.0, Vector2(-(bounds.position.x + float(ox)), -(bounds.position.y + float(oy))))
			add_child(sub_vp)

			await tree.process_frame
			await RenderingServer.frame_post_draw

			var img := sub_vp.get_texture().get_image()
			sub_vp.queue_free()
			if img == null or img.is_empty():
				return false

			var png_bytes := img.save_png_to_buffer()
			var b64 := Marshalls.raw_to_base64(png_bytes)
			var tile_ok := await _upload_capture_payload({
				"game_id": str(_settings.get("game_id", "")),
				"game_version": str(_settings.get("game_version", "1.0.0")),
				"room_name": scene_name,
				"image_base64": b64,
				"tile_x": tx,
				"tile_y": ty,
			})
			if not tile_ok:
				return false

	var manifest_ok := await _upload_capture_payload({
		"game_id": str(_settings.get("game_id", "")),
		"game_version": str(_settings.get("game_version", "1.0.0")),
		"room_name": scene_name,
		"manifest": {
			"width": width,
			"height": height,
			"tileSize": tile_size,
			"columns": cols,
			"rows": rows,
			"originX": bounds.position.x,
			"originY": bounds.position.y,
			"worldWidth": float(width),
			"worldHeight": float(height),
			"mode": "2d",
		},
	})
	if manifest_ok:
		_log("info", ">> LOGLUDO: SceneLytics 2D capture complete for '%s'!" % scene_name)
	return manifest_ok


func _compute_3d_scene_aabb(root: Node) -> AABB:
	var has_aabb := false
	var total := AABB()
	var stack: Array[Node] = [root]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		if n is VisualInstance3D:
			var vi := n as VisualInstance3D
			if vi.visible:
				var local_aabb := vi.get_aabb()
				var world_aabb := vi.global_transform * local_aabb
				if not has_aabb:
					total = world_aabb
					has_aabb = true
				else:
					total = total.merge(world_aabb)
		for c in n.get_children():
			stack.append(c)

	if not has_aabb or total.size.x < 0.5 or total.size.z < 0.5:
		return AABB(Vector3(-25.0, -5.0, -25.0), Vector3(50.0, 20.0, 50.0))

	return total.grow(1.0)


func _capture_3d_scene(cur_scene: Node, scene_name: String) -> bool:
	var tree := get_tree()
	var mode := str(_settings.get("capture_3d_mode", "topdown"))
	var aabb := _compute_3d_scene_aabb(cur_scene)
	var world_w := maxf(1.0, aabb.size.x)
	var world_d := maxf(1.0, aabb.size.z)

	var img_w := 1920
	var img_h := clampi(roundi(float(img_w) * (world_d / world_w)), 480, 3000)

	var img: Image = null
	if mode == "camera":
		await tree.process_frame
		await RenderingServer.frame_post_draw
		img = get_viewport().get_texture().get_image()
		if img != null:
			img_w = img.get_width()
			img_h = img.get_height()
	else:
		var sub_vp := SubViewport.new()
		sub_vp.size = Vector2i(img_w, img_h)
		sub_vp.world_3d = tree.root.world_3d
		sub_vp.render_target_update_mode = SubViewport.UPDATE_ONCE

		var ortho_cam := Camera3D.new()
		ortho_cam.projection = Camera3D.PROJECTION_ORTHOGONAL
		ortho_cam.size = world_d
		ortho_cam.keep_aspect = Camera3D.KEEP_HEIGHT
		ortho_cam.near = 0.05
		ortho_cam.far = maxf(200.0, aabb.size.y + 100.0)
		var center := aabb.get_center()
		ortho_cam.position = Vector3(center.x, aabb.end.y + 25.0, center.z)
		ortho_cam.rotation_degrees = Vector3(-90.0, 0.0, 0.0)

		sub_vp.add_child(ortho_cam)
		add_child(sub_vp)
		ortho_cam.current = true

		await tree.process_frame
		await RenderingServer.frame_post_draw

		img = sub_vp.get_texture().get_image()
		sub_vp.queue_free()

	if img == null or img.is_empty():
		return false

	var png_bytes := img.save_png_to_buffer()
	var b64 := Marshalls.raw_to_base64(png_bytes)
	var tile_ok := await _upload_capture_payload({
		"game_id": str(_settings.get("game_id", "")),
		"game_version": str(_settings.get("game_version", "1.0.0")),
		"room_name": scene_name,
		"image_base64": b64,
		"tile_x": 0,
		"tile_y": 0,
	})
	if not tile_ok:
		return false

	var manifest := {
		"width": img_w,
		"height": img_h,
		"tileSize": maxi(img_w, img_h),
		"columns": 1,
		"rows": 1,
		"mode": "3d_" + mode,
	}
	if mode != "camera":
		manifest["originX"] = aabb.position.x
		manifest["originY"] = aabb.position.z
		manifest["worldWidth"] = world_w
		manifest["worldHeight"] = world_d

	var manifest_ok := await _upload_capture_payload({
		"game_id": str(_settings.get("game_id", "")),
		"game_version": str(_settings.get("game_version", "1.0.0")),
		"room_name": scene_name,
		"manifest": manifest,
	})
	if manifest_ok:
		_log("info", ">> LOGLUDO: SceneLytics 3D capture complete for '%s'!" % scene_name)
	return manifest_ok


func _upload_capture_payload(payload: Dictionary) -> bool:
	var http := HTTPRequest.new()
	http.timeout = 25.0
	add_child(http)
	_capture_active_requests += 1

	var url := str(_settings.get("api_url", DEFAULT_API_URL)).trim_suffix("/") + "/capture"
	var headers := PackedStringArray(["Content-Type: application/json"])
	var err := http.request(url, headers, HTTPClient.METHOD_POST, JSON.stringify(payload))
	if err != OK:
		_capture_active_requests = maxi(0, _capture_active_requests - 1)
		http.queue_free()
		return false

	var res: Array = await http.request_completed
	_capture_active_requests = maxi(0, _capture_active_requests - 1)
	http.queue_free()

	var result_code := int(res[0])
	var http_status := int(res[1])
	if result_code == HTTPRequest.RESULT_SUCCESS and http_status >= 200 and http_status < 300:
		return true
	_log("errors", ">> LOGLUDO ERROR (Capture): HTTP %d (result=%d)" % [http_status, result_code])
	return false


func _discover_project_scenes(base_dir: String = "res://", out: Array[String] = []) -> Array[String]:
	var dir := DirAccess.open(base_dir)
	if dir == null:
		return out
	dir.list_dir_begin()
	var entry := dir.get_next()
	while not entry.is_empty():
		if not entry.begins_with("."):
			var full := (base_dir + entry) if base_dir.ends_with("/") else (base_dir + "/" + entry)
			if dir.current_is_dir():
				if entry != "addons" and entry != ".godot":
					_discover_project_scenes(full, out)
			elif entry.ends_with(".tscn"):
				out.append(full)
		entry = dir.get_next()
	dir.list_dir_end()
	if base_dir == "res://":
		out.sort()
	return out


func _load_capture_queue() -> void:
	var raw := _read_text_file(_storage_path("capture_queue"))
	var gid := str(_settings.get("game_id", ""))
	if not raw.is_empty():
		var parsed = JSON.parse_string(raw)
		if parsed is Dictionary and str(parsed.get("game_id", "")) == gid:
			_capture_queue = parsed
			return
	_capture_queue = {
		"game_id": gid,
		"active": false,
		"attempting_scene": "",
		"completed_scenes": [],
		"skipped_scenes": [],
		"remaining_scenes": [],
	}


func _save_capture_queue() -> void:
	_capture_queue["game_id"] = str(_settings.get("game_id", ""))
	_write_text_file(_storage_path("capture_queue"), JSON.stringify(_capture_queue))


func _mark_capture_scene_completed(scene_path: String) -> void:
	var completed: Array = _capture_queue.get("completed_scenes", [])
	if not completed.has(scene_path):
		completed.append(scene_path)
		_capture_queue["completed_scenes"] = completed
	if str(_capture_queue.get("attempting_scene", "")) == scene_path:
		_capture_queue["attempting_scene"] = ""
	_save_capture_queue()


func _mark_capture_scene_skipped(scene_path: String) -> void:
	var completed: Array = _capture_queue.get("completed_scenes", [])
	var skipped: Array = _capture_queue.get("skipped_scenes", [])
	if not scene_path.is_empty() and not completed.has(scene_path) and not skipped.has(scene_path):
		skipped.append(scene_path)
		_capture_queue["skipped_scenes"] = skipped
	if str(_capture_queue.get("attempting_scene", "")) == scene_path:
		_capture_queue["attempting_scene"] = ""
	_save_capture_queue()


func _get_next_uncaptured_scene() -> String:
	var completed: Array = _capture_queue.get("completed_scenes", [])
	var skipped: Array = _capture_queue.get("skipped_scenes", [])
	var candidates: Array = _capture_queue.get("remaining_scenes", [])
	if candidates.is_empty():
		candidates = _discover_project_scenes()
	for s in candidates:
		var sp := str(s)
		if not completed.has(sp) and not skipped.has(sp):
			return sp
	return ""


# --- PlayLytics In-Game Playtester Overlay ---

func enable_playlytics(options: Dictionary = {}) -> Node:
	if not initialized:
		init()
	if _playlytics != null:
		_playlytics.queue_free()
		_playlytics = null
	var script_res := load("res://addons/logludo/logludo_playlytics.gd")
	if script_res == null:
		_log("errors", ">> LOGLUDO ERROR: Could not load logludo_playlytics.gd")
		return null
	var overlay: CanvasLayer = script_res.new()
	add_child(overlay)
	overlay.configure_and_mount(str(_settings.get("game_id", "")), session_id, str(_settings.get("game_version", "1.0.0")), _current_scene_name, options)
	_playlytics = overlay
	return overlay


func open_playlytics_feedback() -> void:
	if _playlytics != null and _playlytics.has_method("open_feedback"):
		_playlytics.open_feedback()


func finish_playtest() -> void:
	if _playlytics != null and _playlytics.has_method("open_finish"):
		_playlytics.open_finish()


func set_playtest_video_path(path: String) -> void:
	if _playlytics != null and _playlytics.has_method("set_video_path"):
		_playlytics.set_video_path(path)

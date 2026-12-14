@tool
extends EditorPlugin

const AUTOLOAD_NAME := "LogLudo"
const AUTOLOAD_PATH := "res://addons/logludo/logludo.gd"

const SETTING_GAME_ID := "logludo/game_id"
const SETTING_API_URL := "logludo/api_url"
const SETTING_LOG_LEVEL := "logludo/log_level"
const SETTING_CAPTURE_CRASHES := "logludo/capture_crashes"
const SETTING_CAPTURE_HOTKEYS := "logludo/capture_hotkeys_enabled"
const SETTING_CAPTURE_REQUIRE_MODIFIER := "logludo/capture_require_modifier"
const SETTING_AUTO_PERFORMANCE := "logludo/auto_performance"


func _enter_tree() -> void:
	_ensure_project_setting(SETTING_GAME_ID, "", TYPE_STRING, PROPERTY_HINT_NONE, "")
	_ensure_project_setting(SETTING_API_URL, "https://api.logludo.com/v0", TYPE_STRING, PROPERTY_HINT_NONE, "")
	_ensure_project_setting(SETTING_LOG_LEVEL, "info", TYPE_STRING, PROPERTY_HINT_ENUM, "silent,errors,info,verbose")
	_ensure_project_setting(SETTING_CAPTURE_CRASHES, true, TYPE_BOOL, PROPERTY_HINT_NONE, "")
	_ensure_project_setting(SETTING_CAPTURE_HOTKEYS, true, TYPE_BOOL, PROPERTY_HINT_NONE, "")
	_ensure_project_setting(SETTING_CAPTURE_REQUIRE_MODIFIER, true, TYPE_BOOL, PROPERTY_HINT_NONE, "")
	_ensure_project_setting(SETTING_AUTO_PERFORMANCE, true, TYPE_BOOL, PROPERTY_HINT_NONE, "")
	ProjectSettings.save()
	add_autoload_singleton(AUTOLOAD_NAME, AUTOLOAD_PATH)


func _exit_tree() -> void:
	remove_autoload_singleton(AUTOLOAD_NAME)


func _ensure_project_setting(
	key: String,
	default_value: Variant,
	value_type: int,
	hint: int,
	hint_string: String
) -> void:
	if not ProjectSettings.has_setting(key):
		ProjectSettings.set_setting(key, default_value)
	ProjectSettings.set_initial_value(key, default_value)
	ProjectSettings.add_property_info({
		"name": key,
		"type": value_type,
		"hint": hint,
		"hint_string": hint_string,
	})

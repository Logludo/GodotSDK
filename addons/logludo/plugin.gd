@tool
extends EditorPlugin

const AUTOLOAD_NAME := "LogLudo"
const AUTOLOAD_PATH := "res://addons/logludo/logludo.gd"
const DOCK_SCRIPT := preload("res://addons/logludo/scenelytics_3d_dock.gd")

const SETTING_GAME_ID := "logludo/game_id"
const SETTING_API_URL := "logludo/api_url"
const SETTING_SCENELYTICS_3D_URL := "logludo/scenelytics_3d_url"
const SETTING_LOG_LEVEL := "logludo/log_level"
const SETTING_CAPTURE_CRASHES := "logludo/capture_crashes"
const SETTING_CAPTURE_HOTKEYS := "logludo/capture_hotkeys_enabled"
const SETTING_CAPTURE_REQUIRE_MODIFIER := "logludo/capture_require_modifier"
const SETTING_AUTO_PERFORMANCE := "logludo/auto_performance"

var _scenelytics_dock: Control = null


func _enter_tree() -> void:
	_ensure_project_setting(SETTING_GAME_ID, "", TYPE_STRING, PROPERTY_HINT_NONE, "")
	_ensure_project_setting(SETTING_API_URL, "https://api.logludo.com/v0", TYPE_STRING, PROPERTY_HINT_NONE, "")
	_ensure_project_setting(SETTING_SCENELYTICS_3D_URL, "https://dashboard.logludo.com/api/scenelytics/3d", TYPE_STRING, PROPERTY_HINT_NONE, "")
	_ensure_project_setting(SETTING_LOG_LEVEL, "info", TYPE_STRING, PROPERTY_HINT_ENUM, "silent,errors,info,verbose")
	_ensure_project_setting(SETTING_CAPTURE_CRASHES, true, TYPE_BOOL, PROPERTY_HINT_NONE, "")
	_ensure_project_setting(SETTING_CAPTURE_HOTKEYS, true, TYPE_BOOL, PROPERTY_HINT_NONE, "")
	_ensure_project_setting(SETTING_CAPTURE_REQUIRE_MODIFIER, true, TYPE_BOOL, PROPERTY_HINT_NONE, "")
	_ensure_project_setting(SETTING_AUTO_PERFORMANCE, true, TYPE_BOOL, PROPERTY_HINT_NONE, "")
	ProjectSettings.save()
	add_autoload_singleton(AUTOLOAD_NAME, AUTOLOAD_PATH)

	_scenelytics_dock = DOCK_SCRIPT.new()
	add_control_to_dock(DOCK_SLOT_RIGHT_UL, _scenelytics_dock)


func _exit_tree() -> void:
	if _scenelytics_dock != null:
		_scenelytics_dock.clear_overlay()
		remove_control_from_docks(_scenelytics_dock)
		_scenelytics_dock.queue_free()
		_scenelytics_dock = null
	remove_autoload_singleton(AUTOLOAD_NAME)


func _handles(object: Object) -> bool:
	return object is Node3D


func _forward_3d_gui_input(viewport_camera: Camera3D, event: InputEvent) -> int:
	if _scenelytics_dock == null:
		return EditorPlugin.AFTER_GUI_INPUT_PASS
	if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT and event.pressed:
		if _scenelytics_dock.handle_viewport_click(viewport_camera, event.position):
			return EditorPlugin.AFTER_GUI_INPUT_STOP
	return EditorPlugin.AFTER_GUI_INPUT_PASS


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

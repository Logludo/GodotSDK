extends CanvasLayer
## LogLudo PlayLytics in-game playtester overlay for Godot 4.
## Supports all 8 button positions, configurable hotkey, pause + freeze-frame
## screenshot, freehand circle/annotation drawing, comments, exit feedback prompt,
## and uploading recorded gameplay video to Cloudflare Stream (with R2 fallback).

const DEFAULT_DASHBOARD_URL := "https://dash.logludo.com"
const MAX_RECORDED_EVENTS := 600

var _game_id: String = ""
var _sdk_session_id: String = ""
var _game_version: String = "1.0.0"
var _dashboard_url: String = DEFAULT_DASHBOARD_URL
var _token: String = ""
var _tester_name: String = "Playtester"
var _tester_email: String = ""
var _button_position: String = "bottom-right"
var _hotkey: String = "F8"
var _prompt_on_exit: bool = true
var _video_path: String = ""
var _on_pause: Callable = Callable()
var _on_resume: Callable = Callable()

var _session_id: String = ""
var _pairing_code: String = ""
var _code_label: Label = null
var _upload_url: String = ""
var _fallback_upload_url: String = ""
var _started_at_ms: int = 0
var _current_scene: String = "main"
var _scene_timeline: Array[Dictionary] = []
var _events: Array[Dictionary] = []

var _overlay_open: bool = false
var _finished: bool = false
var _quit_pending: bool = false
var _prev_paused: bool = false

var _button: Button = null
var _modal_root: ColorRect = null
var _draw_rect: TextureRect = null
var _draw_overlay: Control = null
var _freeze_image: Image = null
var _comment_edit: TextEdit = null
var _final_edit: TextEdit = null
var _status_label: Label = null
var _rating: int = 0
var _strokes: Array[Dictionary] = []
var _active_stroke: Dictionary = {}
var _is_drawing: bool = false
var _active_color: Color = Color("#ef4444")


func configure_and_mount(
	game_id: String,
	sdk_session_id: String,
	game_version: String,
	initial_scene: String,
	options: Dictionary = {}
) -> void:
	layer = 128
	process_mode = Node.PROCESS_MODE_ALWAYS

	_game_id = game_id
	_sdk_session_id = sdk_session_id
	_game_version = game_version
	_current_scene = initial_scene if not initial_scene.is_empty() else "main"
	_dashboard_url = str(options.get("dashboard_url", DEFAULT_DASHBOARD_URL)).rstrip("/")
	_token = str(options.get("token", ""))
	_tester_name = str(options.get("tester_name", "Playtester"))
	_tester_email = str(options.get("tester_email", ""))
	_button_position = str(options.get("button_position", "bottom-right"))
	_hotkey = str(options.get("hotkey", "F8"))
	_prompt_on_exit = bool(options.get("prompt_on_exit", true))
	_video_path = str(options.get("video_path", ""))
	if options.has("on_pause") and options["on_pause"] is Callable:
		_on_pause = options["on_pause"]
	if options.has("on_resume") and options["on_resume"] is Callable:
		_on_resume = options["on_resume"]

	_started_at_ms = Time.get_ticks_msec()
	_scene_timeline = [{"scene": _current_scene, "startMs": 0, "endMs": 0}]

	if _prompt_on_exit and get_tree() != null:
		get_tree().set_auto_accept_quit(false)

	_build_button()
	_start_remote_session()


func _notification(what: int) -> void:
	if what == NOTIFICATION_WM_CLOSE_REQUEST and _prompt_on_exit and not _finished:
		_quit_pending = true
		open_finish()


func _elapsed_ms() -> int:
	return maxi(0, Time.get_ticks_msec() - _started_at_ms)


func record_scene(scene_name: String) -> void:
	var clean := scene_name.strip_edges()
	if clean.is_empty() or clean == _current_scene:
		return
	var t := _elapsed_ms()
	if not _scene_timeline.is_empty():
		_scene_timeline[_scene_timeline.size() - 1]["endMs"] = t
	_current_scene = clean
	_scene_timeline.append({"scene": clean, "startMs": t, "endMs": t})


func record_event(event_name: String, category: String = "gameplay", detail: String = "") -> void:
	if _events.size() >= MAX_RECORDED_EVENTS:
		return
	_events.append({
		"tMs": _elapsed_ms(),
		"name": event_name.left(120),
		"category": category.left(40),
		"detail": detail.left(200),
	})


func set_video_path(path: String) -> void:
	_video_path = path


func _unhandled_key_input(event: InputEvent) -> void:
	if _overlay_open or _finished:
		return
	if event is InputEventKey and event.pressed and not event.echo:
		var pressed_name := OS.get_keycode_string(event.keycode).to_lower()
		if pressed_name == _hotkey.to_lower():
			get_viewport().set_input_as_handled()
			open_feedback()


func _build_button() -> void:
	if _button != null:
		_button.queue_free()

	var btn := Button.new()
	btn.text = "● Feedback (%s)" % _hotkey
	btn.focus_mode = Control.FOCUS_NONE
	btn.process_mode = Node.PROCESS_MODE_ALWAYS
	btn.add_theme_color_override("font_color", Color("#f4fbf8"))
	btn.add_theme_font_size_override("font_size", 13)

	var sb := StyleBoxFlat.new()
	sb.bg_color = Color("#043b2d")
	sb.border_color = Color("#10b981")
	sb.set_border_width_all(2)
	sb.set_corner_radius_all(10)
	sb.content_margin_left = 12
	sb.content_margin_right = 12
	sb.content_margin_top = 8
	sb.content_margin_bottom = 8
	btn.add_theme_stylebox_override("normal", sb)
	btn.add_theme_stylebox_override("hover", sb)
	btn.add_theme_stylebox_override("pressed", sb)

	_apply_button_anchor(btn, _button_position)
	btn.pressed.connect(open_feedback)
	add_child(btn)
	_button = btn


func _apply_button_anchor(btn: Button, pos: String) -> void:
	var pad := 16.0
	var bw := 148.0
	var bh := 36.0
	match pos:
		"top-left":
			btn.set_anchors_preset(Control.PRESET_TOP_LEFT)
			btn.offset_left = pad; btn.offset_top = pad; btn.offset_right = pad + bw; btn.offset_bottom = pad + bh
		"top-center":
			btn.set_anchors_preset(Control.PRESET_CENTER_TOP)
			btn.offset_left = -bw * 0.5; btn.offset_top = pad; btn.offset_right = bw * 0.5; btn.offset_bottom = pad + bh
		"top-right":
			btn.set_anchors_preset(Control.PRESET_TOP_RIGHT)
			btn.offset_left = -pad - bw; btn.offset_top = pad; btn.offset_right = -pad; btn.offset_bottom = pad + bh
		"middle-left":
			btn.set_anchors_preset(Control.PRESET_CENTER_LEFT)
			btn.offset_left = pad; btn.offset_top = -bh * 0.5; btn.offset_right = pad + bw; btn.offset_bottom = bh * 0.5
		"middle-right":
			btn.set_anchors_preset(Control.PRESET_CENTER_RIGHT)
			btn.offset_left = -pad - bw; btn.offset_top = -bh * 0.5; btn.offset_right = -pad; btn.offset_bottom = bh * 0.5
		"bottom-left":
			btn.set_anchors_preset(Control.PRESET_BOTTOM_LEFT)
			btn.offset_left = pad; btn.offset_top = -pad - bh; btn.offset_right = pad + bw; btn.offset_bottom = -pad
		"bottom-center":
			btn.set_anchors_preset(Control.PRESET_CENTER_BOTTOM)
			btn.offset_left = -bw * 0.5; btn.offset_top = -pad - bh; btn.offset_right = bw * 0.5; btn.offset_bottom = -pad
		_:
			btn.set_anchors_preset(Control.PRESET_BOTTOM_RIGHT)
			btn.offset_left = -pad - bw; btn.offset_top = -pad - bh; btn.offset_right = -pad; btn.offset_bottom = -pad


func _start_remote_session() -> void:
	if not _session_id.is_empty():
		return
	var http := HTTPRequest.new()
	add_child(http)
	http.request_completed.connect(func(_r: int, code: int, _h: PackedStringArray, body: PackedByteArray) -> void:
		http.queue_free()
		if code >= 200 and code < 300:
			var parsed = JSON.parse_string(body.get_string_from_utf8())
			if parsed is Dictionary and bool(parsed.get("success", false)):
				_session_id = str(parsed.get("sessionId", ""))
				_pairing_code = str(parsed.get("pairingCode", ""))
				_upload_url = str(parsed.get("uploadUrl", ""))
				_fallback_upload_url = str(parsed.get("fallbackUploadUrl", ""))
				if not _pairing_code.is_empty():
					_mount_code_badge()
	)
	var payload := {
		"gameId": _game_id,
		"sdkSessionId": _sdk_session_id,
		"testerName": _tester_name,
		"platform": "godot",
		"gameVersion": _game_version,
	}
	if not _token.is_empty():
		payload["token"] = _token
	if not _tester_email.is_empty():
		payload["testerEmail"] = _tester_email
	var headers := PackedStringArray(["Content-Type: application/json"])
	http.request("%s/api/playlytics/sessions" % _dashboard_url, headers, HTTPClient.METHOD_POST, JSON.stringify(payload))


func open_feedback() -> void:
	if _overlay_open or _finished:
		return
	_overlay_open = true
	_strokes.clear()
	_active_stroke = {}
	_is_drawing = false

	# Capture freeze frame before pausing overlay covers viewport
	var vp := get_viewport()
	if vp != null and vp.get_texture() != null:
		_freeze_image = vp.get_texture().get_image()
	else:
		_freeze_image = null

	if get_tree() != null:
		_prev_paused = get_tree().paused
		get_tree().paused = true
	if _on_pause.is_valid():
		_on_pause.call()

	var ts := _elapsed_ms()

	_modal_root = ColorRect.new()
	_modal_root.color = Color(0.004, 0.08, 0.06, 0.90)
	_modal_root.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(_modal_root)

	var center := CenterContainer.new()
	center.set_anchors_preset(Control.PRESET_FULL_RECT)
	_modal_root.add_child(center)

	var panel := PanelContainer.new()
	panel.custom_minimum_size = Vector2(760, 0)
	var psb := StyleBoxFlat.new()
	psb.bg_color = Color("#043b2d")
	psb.border_color = Color("#06523f")
	psb.set_border_width_all(2)
	psb.set_corner_radius_all(16)
	psb.set_content_margin_all(18)
	panel.add_theme_stylebox_override("panel", psb)
	center.add_child(panel)

	var vb := VBoxContainer.new()
	vb.add_theme_constant_override("separation", 12)
	panel.add_child(vb)

	var header := HBoxContainer.new()
	var title := Label.new()
	title.text = "Game Paused — Circle & Annotate (%ds)" % int(ts / 1000.0)
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	title.add_theme_color_override("font_color", Color("#f4fbf8"))
	header.add_child(title)
	var resume_btn := Button.new()
	resume_btn.text = "Resume Game"
	resume_btn.pressed.connect(_close_overlay)
	header.add_child(resume_btn)
	vb.add_child(header)

	if _freeze_image != null:
		var tex := ImageTexture.create_from_image(_freeze_image)
		_draw_rect = TextureRect.new()
		_draw_rect.texture = tex
		_draw_rect.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
		_draw_rect.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
		_draw_rect.custom_minimum_size = Vector2(720, 360)
		_draw_rect.mouse_filter = Control.MOUSE_FILTER_STOP
		vb.add_child(_draw_rect)

		_draw_overlay = Control.new()
		_draw_overlay.set_anchors_preset(Control.PRESET_FULL_RECT)
		_draw_overlay.mouse_filter = Control.MOUSE_FILTER_IGNORE
		_draw_overlay.draw.connect(_on_draw_overlay)
		_draw_rect.add_child(_draw_overlay)
		_draw_rect.gui_input.connect(_on_draw_gui_input)

		var swatch_row := HBoxContainer.new()
		swatch_row.add_theme_constant_override("separation", 8)
		for hex in ["#ef4444", "#f59e0b", "#10b981", "#38bdf8"]:
			var sw := Button.new()
			sw.text = "  "
			sw.custom_minimum_size = Vector2(28, 24)
			var ssb := StyleBoxFlat.new()
			ssb.bg_color = Color(hex)
			ssb.set_corner_radius_all(12)
			sw.add_theme_stylebox_override("normal", ssb)
			sw.add_theme_stylebox_override("hover", ssb)
			var chosen := Color(hex)
			sw.pressed.connect(func() -> void: _active_color = chosen)
			swatch_row.add_child(sw)
		var clear_btn := Button.new()
		clear_btn.text = "Clear Drawings"
		clear_btn.pressed.connect(func() -> void:
			_strokes.clear()
			if _draw_overlay != null:
				_draw_overlay.queue_redraw()
		)
		swatch_row.add_child(clear_btn)
		vb.add_child(swatch_row)

	_comment_edit = TextEdit.new()
	_comment_edit.custom_minimum_size = Vector2(0, 76)
	_comment_edit.placeholder_text = "Describe bugs, confusion, or feedback at this moment..."
	vb.add_child(_comment_edit)

	var footer := HBoxContainer.new()
	var end_btn := Button.new()
	end_btn.text = "End Playtest & Upload"
	end_btn.pressed.connect(func() -> void:
		_close_overlay()
		open_finish()
	)
	footer.add_child(end_btn)

	var spacer := Control.new()
	spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	footer.add_child(spacer)

	var save_btn := Button.new()
	save_btn.text = "Save Note & Resume"
	save_btn.pressed.connect(func() -> void: _submit_annotation(ts))
	footer.add_child(save_btn)
	vb.add_child(footer)


func _on_draw_gui_input(event: InputEvent) -> void:
	if _draw_rect == null:
		return
	var sz := _draw_rect.size
	if sz.x <= 0.0 or sz.y <= 0.0:
		return
	if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT:
		if event.pressed:
			_is_drawing = true
			var pt := {"x": clampf(event.position.x / sz.x, 0.0, 1.0), "y": clampf(event.position.y / sz.y, 0.0, 1.0)}
			_active_stroke = {"color": "#" + _active_color.to_html(false), "width": 4, "points": [pt]}
			_strokes.append(_active_stroke)
		else:
			_is_drawing = false
			_active_stroke = {}
		if _draw_overlay != null:
			_draw_overlay.queue_redraw()
	elif event is InputEventMouseMotion and _is_drawing and not _active_stroke.is_empty():
		var pts: Array = _active_stroke["points"]
		if pts.size() < 400:
			pts.append({"x": clampf(event.position.x / sz.x, 0.0, 1.0), "y": clampf(event.position.y / sz.y, 0.0, 1.0)})
		if _draw_overlay != null:
			_draw_overlay.queue_redraw()


func _on_draw_overlay() -> void:
	if _draw_overlay == null:
		return
	var sz := _draw_overlay.size
	for st in _strokes:
		var pts: Array = st.get("points", [])
		if pts.size() < 2:
			continue
		var col := Color(str(st.get("color", "#ef4444")))
		var poly := PackedVector2Array()
		for p in pts:
			poly.append(Vector2(float(p["x"]) * sz.x, float(p["y"]) * sz.y))
		_draw_overlay.draw_polyline(poly, col, 4.0, true)


func _submit_annotation(ts: int) -> void:
	var comment := _comment_edit.text.strip_edges() if _comment_edit != null else ""
	if comment.is_empty():
		return
	record_event("Playtester Comment", "comment", comment.left(100))

	var screenshot_data_url := ""
	if _freeze_image != null:
		var png_bytes := _freeze_image.save_png_to_buffer()
		if png_bytes.size() > 0:
			screenshot_data_url = "data:image/png;base64," + Marshalls.raw_to_base64(png_bytes)

	if not _session_id.is_empty():
		var http := HTTPRequest.new()
		add_child(http)
		http.request_completed.connect(func(_r: int, _c: int, _h: PackedStringArray, _b: PackedByteArray) -> void: http.queue_free())
		var payload := {
			"timestampMs": ts,
			"sceneName": _current_scene,
			"comment": comment,
			"drawings": _strokes,
		}
		if not screenshot_data_url.is_empty():
			payload["screenshotDataUrl"] = screenshot_data_url
		var headers := PackedStringArray(["Content-Type: application/json"])
		http.request(
			"%s/api/playlytics/sessions/%s/annotations" % [_dashboard_url, _session_id],
			headers,
			HTTPClient.METHOD_POST,
			JSON.stringify(payload)
		)
	_close_overlay()


func _close_overlay() -> void:
	if _modal_root != null:
		_modal_root.queue_free()
		_modal_root = null
	_draw_rect = null
	_draw_overlay = null
	_overlay_open = false
	if get_tree() != null:
		get_tree().paused = _prev_paused
	if _on_resume.is_valid():
		_on_resume.call()


func open_finish() -> void:
	if _finished or _overlay_open:
		return
	_overlay_open = true
	_rating = 0
	if get_tree() != null:
		_prev_paused = get_tree().paused
		get_tree().paused = true
	if _on_pause.is_valid():
		_on_pause.call()

	_modal_root = ColorRect.new()
	_modal_root.color = Color(0.004, 0.08, 0.06, 0.92)
	_modal_root.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(_modal_root)

	var center := CenterContainer.new()
	center.set_anchors_preset(Control.PRESET_FULL_RECT)
	_modal_root.add_child(center)

	var panel := PanelContainer.new()
	panel.custom_minimum_size = Vector2(520, 0)
	var psb := StyleBoxFlat.new()
	psb.bg_color = Color("#043b2d")
	psb.border_color = Color("#06523f")
	psb.set_border_width_all(2)
	psb.set_corner_radius_all(16)
	psb.set_content_margin_all(20)
	panel.add_theme_stylebox_override("panel", psb)
	center.add_child(panel)

	var vb := VBoxContainer.new()
	vb.add_theme_constant_override("separation", 12)
	panel.add_child(vb)

	var heading := Label.new()
	heading.text = "Finish Playtest & Final Feedback"
	heading.add_theme_color_override("font_color", Color("#f4fbf8"))
	vb.add_child(heading)

	var star_row := HBoxContainer.new()
	for n in range(1, 6):
		var sb := Button.new()
		sb.text = "★ %d" % n
		var val := n
		sb.pressed.connect(func() -> void: _rating = val)
		star_row.add_child(sb)
	vb.add_child(star_row)

	_final_edit = TextEdit.new()
	_final_edit.custom_minimum_size = Vector2(0, 96)
	_final_edit.placeholder_text = "Share your overall thoughts, bugs, or favorite moments..."
	vb.add_child(_final_edit)

	_status_label = Label.new()
	_status_label.text = ""
	vb.add_child(_status_label)

	var row := HBoxContainer.new()
	var keep_btn := Button.new()
	keep_btn.text = "Keep Playing"
	keep_btn.pressed.connect(func() -> void:
		_quit_pending = false
		_close_overlay()
	)
	row.add_child(keep_btn)

	var spacer := Control.new()
	spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	row.add_child(spacer)

	var submit_btn := Button.new()
	submit_btn.text = "Upload & Finish"
	submit_btn.pressed.connect(func() -> void: _submit_finish())
	row.add_child(submit_btn)
	vb.add_child(row)


func _submit_finish() -> void:
	var duration_ms := _elapsed_ms()
	if not _scene_timeline.is_empty():
		_scene_timeline[_scene_timeline.size() - 1]["endMs"] = duration_ms
	var feedback := _final_edit.text.strip_edges() if _final_edit != null else ""

	var video_bytes := PackedByteArray()
	if not _video_path.is_empty() and FileAccess.file_exists(_video_path):
		video_bytes = FileAccess.get_file_as_bytes(_video_path)

	if video_bytes.size() > 0 and not _fallback_upload_url.is_empty() and _upload_url.is_empty():
		if _status_label != null:
			_status_label.text = "Uploading video recording..."
		var up_http := HTTPRequest.new()
		add_child(up_http)
		up_http.request_completed.connect(func(_r: int, _c: int, _h: PackedStringArray, _b: PackedByteArray) -> void:
			up_http.queue_free()
			_complete_remote_session(feedback, duration_ms, video_bytes.size(), true)
		)
		var up_headers := PackedStringArray(["Content-Type: video/webm"])
		up_http.request_raw("%s%s" % [_dashboard_url, _fallback_upload_url], up_headers, HTTPClient.METHOD_PUT, video_bytes)
	else:
		_complete_remote_session(feedback, duration_ms, video_bytes.size(), false)


func _complete_remote_session(feedback: String, duration_ms: int, size_bytes: int, uploaded: bool) -> void:
	if _session_id.is_empty():
		_finish_and_cleanup()
		return
	if _status_label != null:
		_status_label.text = "Finalizing playtest session..."
	var http := HTTPRequest.new()
	add_child(http)
	http.request_completed.connect(func(_r: int, _c: int, _h: PackedStringArray, _b: PackedByteArray) -> void:
		http.queue_free()
		_finish_and_cleanup()
	)
	var payload := {
		"finalFeedback": feedback,
		"durationMs": duration_ms,
		"videoSizeBytes": size_bytes,
		"videoUploaded": uploaded,
		"sceneTimeline": _scene_timeline,
		"events": _events,
	}
	if _rating >= 1 and _rating <= 5:
		payload["rating"] = _rating
	var headers := PackedStringArray(["Content-Type: application/json"])
	http.request(
		"%s/api/playlytics/sessions/%s/complete" % [_dashboard_url, _session_id],
		headers,
		HTTPClient.METHOD_POST,
		JSON.stringify(payload)
	)


func _mount_code_badge() -> void:
	if _code_label != null:
		_code_label.queue_free()
	var lbl := Label.new()
	lbl.text = "#%s" % _pairing_code
	lbl.position = Vector2(12, 10)
	lbl.add_theme_color_override("font_color", Color("#6ee7b7"))
	lbl.add_theme_font_size_override("font_size", 12)
	add_child(lbl)
	_code_label = lbl


func _finish_and_cleanup() -> void:
	_finished = true
	_close_overlay()
	if _code_label != null:
		_code_label.queue_free()
		_code_label = null
	if _button != null:
		_button.queue_free()
		_button = null
	if _quit_pending and get_tree() != null:
		get_tree().quit()

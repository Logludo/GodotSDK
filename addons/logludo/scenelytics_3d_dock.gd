@tool
extends VBoxContainer

const OVERLAY_NODE_NAME := "__LogLudoScenelytics3DOverlay"
const DEFAULT_ENDPOINT := "https://dashboard.logludo.com/api/scenelytics/3d"
const DEFAULT_UPLOAD_ENDPOINT := "https://api.logludo.com/v0/scenelytics/3d/scene"

var _endpoint_input: LineEdit
var _game_id_input: LineEdit
var _scene_filter_input: LineEdit
var _point_size_spin: SpinBox
var _fetch_btn: Button
var _upload_glb_btn: Button
var _clear_btn: Button
var _status_label: Label
var _inspector_label: RichTextLabel
var _http: HTTPRequest
var _upload_http: HTTPRequest

var _loaded_points: Array = []
var _point_radius: float = 0.35


func _ready() -> void:
	name = "SceneLytics 3D"
	custom_minimum_size = Vector2(260, 0)

	var title := Label.new()
	title.text = "LogLudo SceneLytics 3D"
	title.add_theme_font_size_override("font_size", 15)
	add_child(title)

	_game_id_input = _add_labeled_input("Game ID", str(ProjectSettings.get_setting("logludo/game_id", "")))
	_endpoint_input = _add_labeled_input("3D API URL", str(ProjectSettings.get_setting("logludo/scenelytics_3d_url", DEFAULT_ENDPOINT)))
	_scene_filter_input = _add_labeled_input("Scene Filter (optional)", "")

	var size_row := HBoxContainer.new()
	var size_lbl := Label.new()
	size_lbl.text = "Point Radius:"
	size_lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	size_row.add_child(size_lbl)
	_point_size_spin = SpinBox.new()
	_point_size_spin.min_value = 0.05
	_point_size_spin.max_value = 5.0
	_point_size_spin.step = 0.05
	_point_size_spin.value = 0.35
	_point_size_spin.value_changed.connect(func(v: float) -> void:
		_point_radius = v
		_rebuild_overlay()
	)
	size_row.add_child(_point_size_spin)
	add_child(size_row)

	var btn_row := HBoxContainer.new()
	_fetch_btn = Button.new()
	_fetch_btn.text = "Fetch & Overlay"
	_fetch_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_fetch_btn.pressed.connect(_on_fetch_pressed)
	btn_row.add_child(_fetch_btn)

	_clear_btn = Button.new()
	_clear_btn.text = "Clear"
	_clear_btn.pressed.connect(clear_overlay)
	btn_row.add_child(_clear_btn)
	add_child(btn_row)

	_upload_glb_btn = Button.new()
	_upload_glb_btn.text = "Export & Upload Scene (.glb)"
	_upload_glb_btn.pressed.connect(_on_upload_glb_pressed)
	add_child(_upload_glb_btn)

	_status_label = Label.new()
	_status_label.text = "Ready. Open a 3D scene and click Fetch."
	_status_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	add_child(_status_label)

	var sep := HSeparator.new()
	add_child(sep)

	var insp_title := Label.new()
	insp_title.text = "Point Inspector (Click point in 3D view)"
	add_child(insp_title)

	_inspector_label = RichTextLabel.new()
	_inspector_label.bbcode_enabled = true
	_inspector_label.custom_minimum_size = Vector2(0, 180)
	_inspector_label.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_inspector_label.text = "[i]No point selected.[/i]"
	add_child(_inspector_label)

	_http = HTTPRequest.new()
	add_child(_http)
	_http.request_completed.connect(_on_http_completed)

	_upload_http = HTTPRequest.new()
	add_child(_upload_http)
	_upload_http.request_completed.connect(_on_upload_completed)


func _add_labeled_input(label_text: String, initial_value: String) -> LineEdit:
	var lbl := Label.new()
	lbl.text = label_text
	add_child(lbl)
	var edit := LineEdit.new()
	edit.text = initial_value
	add_child(edit)
	return edit


func _on_fetch_pressed() -> void:
	var game_id := _game_id_input.text.strip_edges()
	if game_id.is_empty():
		_status_label.text = "Enter a Game ID first."
		return

	var base_url := _endpoint_input.text.strip_edges()
	if base_url.is_empty():
		base_url = DEFAULT_ENDPOINT

	var url := "%s?gameId=%s" % [base_url, game_id.uri_encode()]
	var scene_filter := _scene_filter_input.text.strip_edges()
	if not scene_filter.is_empty():
		url += "&sceneName=" + scene_filter.uri_encode()

	_fetch_btn.disabled = true
	_status_label.text = "Fetching 3D points..."
	var err := _http.request(url)
	if err != OK:
		_fetch_btn.disabled = false
		_status_label.text = "HTTPRequest error: %d" % err


func _on_http_completed(_result: int, response_code: int, _headers: PackedStringArray, body: PackedByteArray) -> void:
	_fetch_btn.disabled = false
	if response_code < 200 or response_code >= 300:
		_status_label.text = "API returned HTTP %d" % response_code
		return

	var json := JSON.new()
	if json.parse(body.get_string_from_utf8()) != OK or not (json.data is Dictionary):
		_status_label.text = "Invalid JSON response."
		return

	var data: Dictionary = json.data
	if not data.get("success", false):
		_status_label.text = str(data.get("error", "Query failed"))
		return

	_loaded_points = data.get("events", [])
	_status_label.text = "Loaded %d 3D points." % _loaded_points.size()
	_rebuild_overlay()


func _rebuild_overlay() -> void:
	clear_overlay()
	if _loaded_points.is_empty():
		return

	var root := EditorInterface.get_edited_scene_root()
	if root == null:
		_status_label.text = "Open a 3D scene in the editor to overlay points."
		return

	var mm_node := MultiMeshInstance3D.new()
	mm_node.name = OVERLAY_NODE_NAME
	# Keep owner = null so the transient overlay is NEVER saved into the .tscn file
	mm_node.owner = null

	var mesh := SphereMesh.new()
	mesh.radius = _point_radius
	mesh.height = _point_radius * 2.0
	mesh.radial_segments = 10
	mesh.rings = 6

	var mat := StandardMaterial3D.new()
	mat.vertex_color_use_as_albedo = true
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mesh.material = mat

	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.use_colors = true
	mm.mesh = mesh
	mm.instance_count = _loaded_points.size()

	for i in range(_loaded_points.size()):
		var pt: Dictionary = _loaded_points[i]
		var pos := Vector3(float(pt.get("x", 0.0)), float(pt.get("y", 0.0)), float(pt.get("z", 0.0)))
		mm.set_instance_transform(i, Transform3D(Basis.IDENTITY, pos))
		mm.set_instance_color(i, _color_for_event(str(pt.get("eventName", ""))))

	mm_node.multimesh = mm
	root.add_child(mm_node)


func clear_overlay() -> void:
	var root := EditorInterface.get_edited_scene_root()
	if root == null:
		return
	var existing := root.get_node_or_null(OVERLAY_NODE_NAME)
	if existing != null:
		existing.queue_free()


func handle_viewport_click(camera: Camera3D, screen_pos: Vector2) -> bool:
	if _loaded_points.is_empty() or camera == null:
		return false

	var ray_origin := camera.project_ray_origin(screen_pos)
	var ray_dir := camera.project_ray_normal(screen_pos)
	var hit_radius_sq := pow(_point_radius * 1.6, 2.0)

	var best_idx := -1
	var best_dist := INF

	for i in range(_loaded_points.size()):
		var pt: Dictionary = _loaded_points[i]
		var pos := Vector3(float(pt.get("x", 0.0)), float(pt.get("y", 0.0)), float(pt.get("z", 0.0)))
		var to_pt := pos - ray_origin
		var proj := to_pt.dot(ray_dir)
		if proj < 0.0:
			continue
		var closest := ray_origin + ray_dir * proj
		if closest.distance_squared_to(pos) <= hit_radius_sq and proj < best_dist:
			best_dist = proj
			best_idx = i

	if best_idx == -1:
		return false

	var sel: Dictionary = _loaded_points[best_idx]
	_inspector_label.text = (
		"[b]%s[/b]\n"
		+ "Scene: %s\n"
		+ "Pos: [%.2f, %.2f, %.2f]\n"
		+ "Version: %s\n"
		+ "Time: %s\n"
		+ "Payload: %s"
	) % [
		str(sel.get("eventName", "point")),
		str(sel.get("sceneName", "")),
		float(sel.get("x", 0.0)),
		float(sel.get("y", 0.0)),
		float(sel.get("z", 0.0)),
		str(sel.get("gameVersion", "")),
		str(sel.get("timestamp", "")),
		JSON.stringify(sel.get("metadata", {})),
	]
	return true


func _on_upload_glb_pressed() -> void:
	var game_id := _game_id_input.text.strip_edges()
	if game_id.is_empty():
		_status_label.text = "Enter a Game ID first."
		return

	var root := EditorInterface.get_edited_scene_root()
	if root == null:
		_status_label.text = "Open a 3D scene first to export."
		return

	# Remove transient overlay before exporting geometry
	clear_overlay()

	var scene_name := _scene_filter_input.text.strip_edges()
	if scene_name.is_empty():
		scene_name = root.name

	_upload_glb_btn.disabled = true
	_status_label.text = "Exporting '%s' to GLB..." % scene_name

	var doc := GLTFDocument.new()
	var state := GLTFState.new()
	var err := doc.append_from_scene(root, state)
	if err != OK:
		_upload_glb_btn.disabled = false
		_status_label.text = "GLTF export failed (%d)." % err
		return

	var glb_bytes: PackedByteArray = doc.generate_buffer(state)
	if glb_bytes.is_empty():
		_upload_glb_btn.disabled = false
		_status_label.text = "GLB buffer is empty."
		return

	var api_base := str(ProjectSettings.get_setting("logludo/api_url", "https://api.logludo.com/v0")).rstrip("/")
	var upload_url := "%s/scenelytics/3d/scene" % api_base
	var payload := JSON.stringify({
		"game_id": game_id,
		"game_version": str(ProjectSettings.get_setting("application/config/version", "1.0.0")),
		"scene_name": scene_name,
		"glb_base64": Marshalls.raw_to_base64(glb_bytes),
	})

	_status_label.text = "Uploading %.1f KB GLB..." % (glb_bytes.size() / 1024.0)
	var req_err := _upload_http.request(upload_url, ["Content-Type: application/json"], HTTPClient.METHOD_POST, payload)
	if req_err != OK:
		_upload_glb_btn.disabled = false
		_status_label.text = "Upload HTTPRequest error: %d" % req_err


func _on_upload_completed(_result: int, response_code: int, _headers: PackedStringArray, body: PackedByteArray) -> void:
	_upload_glb_btn.disabled = false
	if response_code >= 200 and response_code < 300:
		_status_label.text = "Scene .glb uploaded successfully!"
	else:
		_status_label.text = "GLB upload failed (HTTP %d): %s" % [response_code, body.get_string_from_utf8().left(120)]
	_rebuild_overlay()


func _color_for_event(event_name: String) -> Color:
	match event_name.to_lower():
		"player_death", "death":
			return Color("#f43f5e")
		"fps_drop":
			return Color("#f59e0b")
		"stuck_detected", "stuck":
			return Color("#fb923c")
		"checkpoint_reached", "checkpoint":
			return Color("#10b981")
		"path_sample", "breadcrumb":
			return Color("#38bdf8")
		_:
			return Color("#a855f7")

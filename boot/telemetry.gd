extends Node

const POSTHOG_HOST := "https://us.i.posthog.com"
const POSTHOG_API_KEY := "phc_y8i5n5QKdXEgBQsBeSHzidWVMnoverLR6KshN4d2t8hP"
const FLUSH_INTERVAL_SEC := 30.0
const UPLOAD_TIMEOUT_SEC := 15.0
const INSTALL_ID_PATH := "user://install_id"
const SESSION_FLAG_PATH := "user://session_active"
const GUID_BYTES := 16
const BYTES_PER_MB := 1048576.0
const MSEC_PER_SEC := 1000.0

const FRAME_FAST_MS := 8.0
const FRAME_60FPS_MS := 16.0
const STUTTER_MS := 33.0
const LONG_FRAME_MS := 50.0
const SEVERE_STUTTER_MS := 100.0

const PENDING_MAX := 256
const LOG_QUEUE_MAX := 200
const LOG_EVENT_MAX_LINES := 150
const CRASH_LOG_MAX_CHARS := 4096
const LOG_REDACT_PATTERN := "(?i)((?:token|secret|password|authorization|bearer)[=:\\\"]\\s*)\\S+"
const ERROR_TYPE_NAMES: Array[String] = ["error", "warning", "script", "shader"]


class CaptureLogger extends Logger:
	var _mutex := Mutex.new()
	var _lines: Array[String] = []
	var _errors: Array[Dictionary] = []
	var _dropped := 0

	func _log_message(message: String, error: bool) -> void:
		var text := message.strip_edges()
		if text.is_empty():
			return
		_mutex.lock()
		if _lines.size() < LOG_QUEUE_MAX:
			_lines.append(("[err] " if error else "") + text)
		else:
			_dropped += 1
		_mutex.unlock()

	func _log_error(
		function: String,
		file: String,
		line: int,
		code: String,
		rationale: String,
		_editor_notify: bool,
		error_type: int,
		script_backtraces: Array[ScriptBacktrace]
	) -> void:
		var trace := ""
		for backtrace in script_backtraces:
			if not backtrace.is_empty():
				trace = str(backtrace)
				break
		var type_name := (
			ERROR_TYPE_NAMES[error_type]
			if error_type >= 0 and error_type < ERROR_TYPE_NAMES.size()
			else str(error_type)
		)
		_mutex.lock()
		if _errors.size() < LOG_QUEUE_MAX:
			_errors.append({
				"type": type_name,
				"file": file,
				"line": line,
				"func": function,
				"msg": rationale if not rationale.is_empty() else code,
				"trace": trace,
			})
		else:
			_dropped += 1
		_mutex.unlock()

	func drain() -> Dictionary:
		_mutex.lock()
		var result := {"lines": _lines, "errors": _errors, "dropped": _dropped}
		_lines = []
		_errors = []
		_dropped = 0
		_mutex.unlock()
		return result


var _logger: CaptureLogger = null
var _install_id := ""
var _session_id := ""
var _session_start_msec := 0
var _enabled := true
var _upload_enabled := false
var _client_version := ""
var _game_version := ""
var _session_flag_abs_path := ""
var _log_dir := ""
var _active_log_name := ""

var _pending: Array[Dictionary] = []
var _uploading := false
var _log_redact := RegEx.new()

var _window_start_msec := 0
var _window_frames := 0
var _window_dt_sum_ms := 0.0
var _window_dt_max_ms := 0.0
var _window_stutters := 0
var _window_long_frames := 0
var _window_buckets := PackedInt32Array([0, 0, 0, 0, 0, 0])

var _flush_timer: Timer
var _http: HTTPRequest


func _init() -> void:
	if OS.get_cmdline_user_args().has("--no-telemetry"):
		_enabled = false
		return
	_logger = CaptureLogger.new()
	OS.add_logger(_logger)


func _ready() -> void:
	if not _enabled:
		set_process(false)
		return
	var args := OS.get_cmdline_user_args()
	_upload_enabled = (
		not POSTHOG_API_KEY.is_empty()
		and (not OS.has_feature("editor") or args.has("--telemetry"))
	)
	_client_version = str(ProjectSettings.get_setting("application/config/version", ""))
	_session_flag_abs_path = ProjectSettings.globalize_path(SESSION_FLAG_PATH)
	var log_path := str(ProjectSettings.get_setting("debug/file_logging/log_path", "user://logs/godot.log"))
	_log_dir = log_path.get_base_dir()
	_active_log_name = log_path.get_file()
	_log_redact.compile(LOG_REDACT_PATTERN)

	_install_id = _load_or_create_install_id()
	_session_id = _new_guid()
	_session_start_msec = Time.get_ticks_msec()
	_window_start_msec = _session_start_msec

	var crashed_last := FileAccess.file_exists(SESSION_FLAG_PATH)
	_write_session_flag()

	_http = HTTPRequest.new()
	_http.name = "TelemetryUpload"
	_http.use_threads = true
	_http.timeout = UPLOAD_TIMEOUT_SEC
	add_child(_http)
	_http.request_completed.connect(_on_upload_completed)

	_flush_timer = Timer.new()
	_flush_timer.name = "FlushTimer"
	_flush_timer.wait_time = FLUSH_INTERVAL_SEC
	add_child(_flush_timer)
	_flush_timer.timeout.connect(_on_flush_timeout)
	_flush_timer.start()

	event("boot", _hardware_props(crashed_last))
	if crashed_last:
		_report_previous_crash()
	_flush_pending.call_deferred()


func _process(delta: float) -> void:
	var frame_ms := delta * MSEC_PER_SEC
	_window_frames += 1
	_window_dt_sum_ms += frame_ms
	if frame_ms > _window_dt_max_ms:
		_window_dt_max_ms = frame_ms
	if frame_ms < FRAME_FAST_MS:
		_window_buckets[0] += 1
	elif frame_ms < FRAME_60FPS_MS:
		_window_buckets[1] += 1
	elif frame_ms < STUTTER_MS:
		_window_buckets[2] += 1
	elif frame_ms < LONG_FRAME_MS:
		_window_buckets[3] += 1
		_window_stutters += 1
	elif frame_ms < SEVERE_STUTTER_MS:
		_window_buckets[4] += 1
		_window_stutters += 1
		_window_long_frames += 1
	else:
		_window_buckets[5] += 1
		_window_stutters += 1
		_window_long_frames += 1


func _notification(what: int) -> void:
	if what == NOTIFICATION_WM_CLOSE_REQUEST:
		_end_session()


func _exit_tree() -> void:
	_end_session()


func event(kind: String, data: Dictionary = {}) -> void:
	if not _enabled or _pending.size() >= PENDING_MAX:
		return
	var props := data.duplicate()
	props["sid"] = _session_id
	props["client_v"] = _client_version
	if not _game_version.is_empty():
		props["game_v"] = _game_version
	_pending.append({
		"event": kind,
		"distinct_id": _install_id,
		"timestamp": Time.get_datetime_string_from_system(true),
		"properties": props,
	})


func watch(updater: PackUpdater) -> void:
	if not _enabled:
		return
	updater.pack_finished.connect(_on_pack_finished)
	updater.update_completed.connect(_on_update_completed)
	updater.update_failed.connect(_on_update_failed)
	updater.offline_ready.connect(_on_offline_ready)


func _on_flush_timeout() -> void:
	_emit_perf()
	_drain_logger()
	_flush_pending()


func _emit_perf() -> void:
	var now_msec := Time.get_ticks_msec()
	var window_sec := maxf(float(now_msec - _window_start_msec) / MSEC_PER_SEC, 0.001)
	var scene_name := ""
	if get_tree().current_scene != null:
		scene_name = get_tree().current_scene.scene_file_path.get_file().get_basename()
	event("perf", {
		"scene": scene_name,
		"window_s": snappedf(window_sec, 0.1),
		"frames": _window_frames,
		"fps_avg": snappedf(float(_window_frames) / window_sec, 0.1),
		"dt_avg_ms": snappedf(_window_dt_sum_ms / maxf(float(_window_frames), 1.0), 0.1),
		"dt_max_ms": snappedf(_window_dt_max_ms, 0.1),
		"stutters": _window_stutters,
		"long_frames": _window_long_frames,
		"buckets_ms": Array(_window_buckets),
		"mem_static_mb": snappedf(Performance.get_monitor(Performance.MEMORY_STATIC) / BYTES_PER_MB, 0.1),
		"draw_calls": int(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME)),
		"vid_mem_mb": snappedf(Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED) / BYTES_PER_MB, 0.1),
	})
	_window_start_msec = now_msec
	_window_frames = 0
	_window_dt_sum_ms = 0.0
	_window_dt_max_ms = 0.0
	_window_stutters = 0
	_window_long_frames = 0
	_window_buckets.fill(0)


func _drain_logger() -> void:
	if _logger == null:
		return
	var drained := _logger.drain()
	var lines: Array = drained["lines"]
	var errors: Array = drained["errors"]
	var dropped: int = drained["dropped"]
	if not lines.is_empty() or dropped > 0:
		event("logs", {"lines": lines.slice(0, LOG_EVENT_MAX_LINES), "dropped": dropped})
	if not errors.is_empty():
		event("errors", {"items": errors.slice(0, LOG_EVENT_MAX_LINES)})


func _flush_pending() -> void:
	if not _upload_enabled or _uploading or _pending.is_empty():
		return
	var batch := _pending
	_pending = []
	var payload := _log_redact.sub(
		JSON.stringify({"api_key": POSTHOG_API_KEY, "batch": batch}),
		"$1[redacted]",
		true
	)
	_uploading = true
	var err := _http.request(
		POSTHOG_HOST + "/batch/",
		PackedStringArray(["Content-Type: application/json"]),
		HTTPClient.METHOD_POST,
		payload
	)
	if err != OK:
		_uploading = false


func _on_upload_completed(_result: int, _code: int, _headers: PackedStringArray, _body: PackedByteArray) -> void:
	_uploading = false


func _on_pack_finished(pack_id: String, size_bytes: int, download_ms: int, extract_ms: int) -> void:
	var download_sec := maxf(float(download_ms) / MSEC_PER_SEC, 0.001)
	event("pack_update", {
		"pack": pack_id,
		"bytes": size_bytes,
		"download_ms": download_ms,
		"extract_ms": extract_ms,
		"mbps": snappedf(float(size_bytes) / BYTES_PER_MB / download_sec, 0.1),
	})


func _on_update_completed(needs_restart: bool, version: String) -> void:
	_game_version = version
	event("update_completed", {"needs_restart": needs_restart, "version": version})


func _on_update_failed(message: String, can_offline: bool) -> void:
	event("update_failed", {"reason": message, "can_offline": can_offline})


func _on_offline_ready(version: String) -> void:
	_game_version = version
	event("update_offline_ready", {"version": version})


func _end_session() -> void:
	if not _enabled or _session_id.is_empty():
		return
	_drain_logger()
	var duration_sec := int(float(Time.get_ticks_msec() - _session_start_msec) / MSEC_PER_SEC)
	event("session_end", {"duration_s": duration_sec})
	DirAccess.remove_absolute(_session_flag_abs_path)
	_session_id = ""
	_flush_pending()


func _report_previous_crash() -> void:
	var rotated: Array[String] = []
	for file_name in DirAccess.get_files_at(_log_dir):
		if file_name != _active_log_name and file_name.ends_with(".log"):
			rotated.append(file_name)
	if rotated.is_empty():
		return
	rotated.sort()
	var last_log := FileAccess.get_file_as_string(_log_dir.path_join(rotated[rotated.size() - 1]))
	var crash_idx := last_log.find("Program crashed with signal")
	if crash_idx == -1:
		return
	event("crash", {"backtrace": last_log.substr(crash_idx, CRASH_LOG_MAX_CHARS)})


func _hardware_props(crashed_last: bool) -> Dictionary:
	var memory_info := OS.get_memory_info()
	var screen_size := DisplayServer.screen_get_size()
	return {
		"os": OS.get_name(),
		"os_version": OS.get_version(),
		"arch": Engine.get_architecture_name(),
		"cpu": OS.get_processor_name(),
		"cores": OS.get_processor_count(),
		"ram_mb": int(float(memory_info.get("physical", 0)) / BYTES_PER_MB),
		"gpu": RenderingServer.get_video_adapter_name(),
		"gpu_vendor": RenderingServer.get_video_adapter_vendor(),
		"gpu_type": int(RenderingServer.get_video_adapter_type()),
		"render_method": RenderingServer.get_current_rendering_method(),
		"render_driver": RenderingServer.get_current_rendering_driver_name(),
		"screen": "%dx%d" % [screen_size.x, screen_size.y],
		"locale": OS.get_locale(),
		"editor": OS.has_feature("editor"),
		"crashed_last_session": crashed_last,
	}


func _write_session_flag() -> void:
	var file := FileAccess.open(SESSION_FLAG_PATH, FileAccess.WRITE)
	if file != null:
		file.store_string(_session_id)
		file.close()


func _load_or_create_install_id() -> String:
	var install_id := FileAccess.get_file_as_string(INSTALL_ID_PATH).strip_edges()
	if install_id.is_empty():
		install_id = _new_guid()
		var file := FileAccess.open(INSTALL_ID_PATH, FileAccess.WRITE)
		if file != null:
			file.store_string(install_id)
			file.close()
	return install_id


func _new_guid() -> String:
	return Crypto.new().generate_random_bytes(GUID_BYTES).hex_encode()

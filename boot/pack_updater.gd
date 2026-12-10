class_name PackUpdater
extends Node

signal check_started
signal version_detected(version: String)
signal pack_download_started(pack_id: String, shown_pct: float, step_caption: String)
signal download_progress_changed(shown_pct: float, step_caption: String)
signal extract_started(shown_pct: float)
signal update_completed(needs_restart: bool, version: String)
signal offline_ready(version: String)
signal update_failed(message: String, can_offline: bool)

const MANIFEST_URL := "https://download.ko-client.online/version.json"
const MANIFEST_TIMEOUT_SEC := 10.0
const DOWNLOAD_TIMEOUT_SEC := 600.0
const DOWNLOAD_CHUNK_SIZE := 1048576
const MAX_CONCURRENT_DOWNLOADS := 3
const MIN_PACK_WEIGHT_BYTES := 1048576

const DOWNLOAD_WEIGHT_RATIO := 0.92
const EXTRACT_WEIGHT_RATIO := 0.95
const MAX_ACTIVE_PERCENT := 99.0
const ALMOST_READY_PERCENT := 92.0
const PROGRESS_EMIT_STEP := 0.25

const REQUIRED_OFFLINE_PACKS: Array[String] = [
	"game.pck",
	"assets_core.pck",
	"assets_maps.pck",
	"assets_skins.pck",
]

@export var manifest_request: HTTPRequest
@export var download_request: HTTPRequest


class PackTask extends RefCounted:
	var id := ""
	var is_main := false
	var target_path := ""
	var version := ""
	var url := ""
	var size := 0

	func weight() -> int:
		return maxi(size, MIN_PACK_WEIGHT_BYTES)


class DownloadSlot extends RefCounted:
	var index := 0
	var http: HTTPRequest = null
	var task: PackTask = null
	var download_path := ""
	var generation := 0
	var active := false


var _slots: Array[DownloadSlot] = []
var _extract_workers: Dictionary = {}
var _extracting_tasks: Dictionary = {}

var _base_dir := ""
var _data_dir := ""
var _installed_path := ""

var _installed: Dictionary = {}
var _running_version := ""
var _remote_version := ""
var _pending_etag := ""
var _generation := 0

var _queue: Array[PackTask] = []
var _next_dispatch_index := 0
var _completed_count := 0
var _queue_total_bytes := 0
var _queue_done_bytes := 0
var _shown_pct := 0.0
var _last_emitted_pct := -1.0
var _last_pct_int := -1
var _needs_restart := false


func _ready() -> void:
	set_process(false)
	_configure_http_requests()


func _exit_tree() -> void:
	_cancel_active_downloads()
	_wait_all_extract_workers()


func _process(_delta: float) -> void:
	_update_download_progress()


func initialize(running_version: String) -> String:
	_running_version = running_version
	_base_dir = OS.get_executable_path().get_base_dir()
	_data_dir = _base_dir.path_join("data")
	_installed_path = _data_dir.path_join("installed.json")

	DirAccess.make_dir_recursive_absolute(_data_dir)
	PackUpdaterIO.remove_old_dll_backups(_base_dir)
	PackUpdaterIO.cleanup_temp_files(_data_dir)

	_installed = PackUpdaterIO.read_json_file(_installed_path)
	return get_display_version()


func get_display_version() -> String:
	return str(_installed.get("version", _running_version))


func mount_local_packs() -> bool:
	if _base_dir.is_empty():
		return false
	return PackUpdaterIO.mount_data_packs(_base_dir)


func start_check() -> void:
	_generation += 1
	manifest_request.cancel_request()
	_cancel_active_downloads()
	_wait_all_extract_workers()
	set_process(false)
	_needs_restart = false
	_pending_etag = ""
	check_started.emit()

	var headers := PackedStringArray()
	var saved_etag := str(_installed.get("etag", ""))
	if not saved_etag.is_empty() and _has_local_assets() and not str(_installed.get("version", "")).is_empty():
		headers.append("If-None-Match: " + saved_etag)

	var err := manifest_request.request(MANIFEST_URL, headers, HTTPClient.METHOD_GET)
	if err != OK:
		push_error("[KO-Updater] Manifest request failed (err %d)" % err)
		_handle_offline_or_error("Can't connect to update server. Check your internet and try again.")


func _configure_http_requests() -> void:
	if manifest_request == null:
		manifest_request = HTTPRequest.new()
		manifest_request.name = "ManifestRequest"
		manifest_request.timeout = MANIFEST_TIMEOUT_SEC
		manifest_request.use_threads = true
		add_child(manifest_request)
	if not manifest_request.request_completed.is_connected(_on_manifest_completed):
		manifest_request.request_completed.connect(_on_manifest_completed)

	if download_request == null:
		download_request = _create_download_http("DownloadRequest")

	_slots.clear()
	for i in range(MAX_CONCURRENT_DOWNLOADS):
		var http := download_request if i == 0 else _create_download_http("DownloadRequest%d" % (i + 1))
		http.download_chunk_size = DOWNLOAD_CHUNK_SIZE
		http.accept_gzip = false
		http.timeout = DOWNLOAD_TIMEOUT_SEC
		http.use_threads = true
		var slot := DownloadSlot.new()
		slot.index = i
		slot.http = http
		var handler := _on_slot_download_completed.bind(slot)
		if not http.request_completed.is_connected(handler):
			http.request_completed.connect(handler)
		_slots.append(slot)


func _create_download_http(node_name: String) -> HTTPRequest:
	var req := HTTPRequest.new()
	req.name = node_name
	req.timeout = DOWNLOAD_TIMEOUT_SEC
	req.use_threads = true
	req.download_chunk_size = DOWNLOAD_CHUNK_SIZE
	req.accept_gzip = false
	add_child(req)
	return req


func _on_manifest_completed(result: int, code: int, headers: PackedStringArray, body: PackedByteArray) -> void:
	if result == HTTPRequest.RESULT_SUCCESS and code == 304:
		var local_ver := get_display_version()
		if _has_local_assets():
			version_detected.emit(local_ver)
			update_completed.emit(false, local_ver)
			return
		_installed.erase("etag")
		start_check()
		return

	if not _is_http_ok(result, code):
		push_error("[KO-Updater] Manifest fetch failed (result=%d, http=%d)" % [result, code])
		_handle_offline_or_error("Can't connect to update server. Check your internet and try again.")
		return

	_pending_etag = _extract_header(headers, "etag")

	var parsed: Variant = JSON.parse_string(body.get_string_from_utf8())
	if not (parsed is Dictionary):
		_handle_offline_or_error("Can't reach update server right now. Please try again.")
		return

	_plan_updates(parsed as Dictionary)


func _plan_updates(manifest: Dictionary) -> void:
	_remote_version = str(manifest.get("version", ""))
	if not _remote_version.is_empty():
		version_detected.emit(_remote_version)

	var packs_val: Variant = manifest.get("packs", {})
	if not (packs_val is Dictionary) or (packs_val as Dictionary).is_empty():
		_handle_offline_or_error("Update info isn't available right now. Please try again.")
		return

	_queue = _build_update_queue(packs_val as Dictionary)
	if _queue.is_empty():
		_commit_manifest_metadata()
		update_completed.emit(false, _remote_version)
		return

	_next_dispatch_index = 0
	_completed_count = 0
	_queue_done_bytes = 0
	_queue_total_bytes = 0
	_shown_pct = 0.0
	_last_emitted_pct = -1.0
	_last_pct_int = -1
	_extracting_tasks.clear()
	for task in _queue:
		_queue_total_bytes += task.weight()
	_pump_downloads()


func _build_update_queue(packs: Dictionary) -> Array[PackTask]:
	var installed_packs: Dictionary = _installed.get("packs", {})
	var tasks: Array[PackTask] = []

	for pack_id in PackUpdaterIO.ordered_pack_ids(packs):
		var spec_val: Variant = packs[pack_id]
		if not (spec_val is Dictionary):
			continue
		var spec := spec_val as Dictionary
		var is_main := pack_id == "game"
		var file_name := str(spec.get("file", pack_id + ".pck"))
		var target_path := _data_dir.path_join(file_name)
		var remote_ver := str(spec.get("version", _remote_version))
		var local_ver := str(installed_packs.get(pack_id, ""))

		var needs_download := local_ver != remote_ver or not PackUpdaterIO.is_valid_pck(target_path)
		if needs_download:
			var task := PackTask.new()
			task.id = pack_id
			task.is_main = is_main
			task.target_path = target_path
			task.version = remote_ver
			task.url = PackUpdaterIO.resolve_url(MANIFEST_URL, str(spec.get("url", "")))
			task.size = int(spec.get("size", 0))
			tasks.append(task)

	return tasks


func _pump_downloads() -> void:
	var gen := _generation
	for slot in _slots:
		if slot.active or _next_dispatch_index >= _queue.size():
			continue
		var task := _queue[_next_dispatch_index]
		_next_dispatch_index += 1
		if task.url.is_empty():
			_fail_update("Couldn't download the update. Please try Retry.", _has_local_assets())
			return

		var is_zip := task.url.to_lower().split("?")[0].ends_with(".zip")
		var suffix := ".zip.download" if is_zip else ".pck.download"
		var download_path := _data_dir.path_join("%s.g%d%s" % [task.id, gen, suffix])
		PackUpdaterIO.remove_if_exists(download_path)

		slot.task = task
		slot.download_path = download_path
		slot.generation = gen
		slot.active = true
		slot.http.download_file = download_path

		pack_download_started.emit(task.id, _shown_pct, _step_caption(_shown_pct))
		var err := slot.http.request(task.url, PackedStringArray(), HTTPClient.METHOD_GET)
		if err != OK:
			slot.active = false
			slot.task = null
			slot.http.download_file = ""
			_fail_update("Can't connect to update server. Check your internet and try again.", _has_local_assets())
			return

	set_process(_active_download_count() > 0)


func _update_download_progress() -> void:
	var overall_done := float(_queue_done_bytes)
	for slot in _slots:
		if not slot.active or slot.task == null:
			continue
		var downloaded := slot.http.get_downloaded_bytes()
		var pack_total := slot.http.get_body_size()
		if pack_total <= 0:
			pack_total = slot.task.size
		var frac := clampf(float(downloaded) / float(pack_total), 0.0, 1.0) if pack_total > 0 else 0.0
		overall_done += float(slot.task.weight()) * (frac * DOWNLOAD_WEIGHT_RATIO)

	for task_val in _extracting_tasks.values():
		var task := task_val as PackTask
		if task != null:
			overall_done += float(task.weight()) * EXTRACT_WEIGHT_RATIO

	_shown_pct = _advance_percent(overall_done)

	var pct_int := int(floor(_shown_pct))
	var caption := ""
	if pct_int != _last_pct_int:
		_last_pct_int = pct_int
		caption = _step_caption(_shown_pct)
	elif _shown_pct - _last_emitted_pct < PROGRESS_EMIT_STEP:
		return

	_last_emitted_pct = _shown_pct
	download_progress_changed.emit(_shown_pct, caption)


func _on_slot_download_completed(
	result: int,
	code: int,
	_headers: PackedStringArray,
	_body: PackedByteArray,
	slot: DownloadSlot,
) -> void:
	var task := slot.task
	var download_path := slot.download_path
	var gen := slot.generation
	slot.active = false
	slot.task = null
	slot.download_path = ""
	slot.http.download_file = ""

	if gen != _generation or task == null:
		PackUpdaterIO.remove_if_exists(download_path)
		return

	if not _is_http_ok(result, code):
		PackUpdaterIO.remove_if_exists(download_path)
		_fail_update("Update download failed. Check your internet and try Retry.", _has_local_assets())
		return

	if task.size > 0 and PackUpdaterIO.file_size(download_path) != task.size:
		PackUpdaterIO.remove_if_exists(download_path)
		_fail_update("Update file was interrupted. Please try Retry.", _has_local_assets())
		return

	_pump_downloads()
	if gen != _generation:
		PackUpdaterIO.remove_if_exists(download_path)
		return

	if PackUpdaterIO.is_zip_file(download_path):
		_start_extract(gen, task, download_path)
		return

	_finalize_pack(task, download_path, {})


func _start_extract(gen: int, task: PackTask, zip_path: String) -> void:
	var tmp_pck_path := _data_dir.path_join("%s.g%d.pck.tmp" % [task.id, gen])
	PackUpdaterIO.remove_if_exists(tmp_pck_path)

	var worker_key := _worker_key(gen, task.id)
	_extracting_tasks[worker_key] = task
	var worker_id := WorkerThreadPool.add_task(
		_run_extract_worker.bind(gen, task, zip_path, tmp_pck_path)
	)
	_extract_workers[worker_key] = worker_id

	if _active_download_count() == 0:
		set_process(false)
		_update_download_progress()
		extract_started.emit(_shown_pct)


func _run_extract_worker(gen: int, task: PackTask, zip_path: String, out_pck_path: String) -> void:
	var extract_result := (
		PackUpdaterIO.extract_main_pack_from_zip(zip_path, out_pck_path)
		if task.is_main
		else PackUpdaterIO.extract_pck_from_zip(zip_path, out_pck_path)
	)
	_on_extract_done.call_deferred(gen, task, zip_path, out_pck_path, extract_result)


func _on_extract_done(
	gen: int,
	task: PackTask,
	zip_path: String,
	tmp_pck_path: String,
	extract_result: PackUpdaterIO.ExtractResult,
) -> void:
	var worker_key := _worker_key(gen, task.id)
	_reap_extract_worker(worker_key)
	_extracting_tasks.erase(worker_key)
	PackUpdaterIO.remove_if_exists(zip_path)

	if gen != _generation:
		_cleanup_staged_files(tmp_pck_path, extract_result.staged_dlls)
		return

	if not extract_result.is_ok:
		_cleanup_staged_files(tmp_pck_path, extract_result.staged_dlls)
		_fail_update(extract_result.error_message, _has_local_assets())
		return

	_finalize_pack(task, tmp_pck_path, extract_result.staged_dlls)


func _finalize_pack(task: PackTask, staged_pck: String, staged_dlls: Dictionary) -> void:
	if not PackUpdaterIO.is_valid_pck(staged_pck):
		_cleanup_staged_files(staged_pck, staged_dlls)
		_fail_update("Update file was interrupted. Please try Retry.", _has_local_assets())
		return

	var swap_error := PackUpdaterIO.replace_file(staged_pck, task.target_path)
	if not swap_error.is_empty():
		_cleanup_staged_files(staged_pck, staged_dlls)
		_fail_update(swap_error, false)
		return

	if task.is_main and not staged_dlls.is_empty():
		for dll_name in staged_dlls.keys():
			var dll_target := _base_dir.path_join(str(dll_name))
			var dll_result := PackUpdaterIO.replace_dll(str(staged_dlls[dll_name]), dll_target)
			if not dll_result.is_ok:
				_cleanup_staged_files("", staged_dlls)
				_fail_update(dll_result.error_message, false)
				return
			if dll_result.requires_restart:
				_needs_restart = true

	_record_pack_version(task.id, task.version)
	_queue_done_bytes += task.weight()
	_completed_count += 1
	_shown_pct = _advance_percent(float(_queue_done_bytes))

	if _completed_count >= _queue.size():
		set_process(false)
		_commit_manifest_metadata()
		update_completed.emit(_needs_restart, _remote_version)
		return

	_pump_downloads()
	if _active_download_count() == 0 and not _extracting_tasks.is_empty():
		extract_started.emit(_shown_pct)


func _fail_update(message: String, can_offline: bool) -> void:
	_generation += 1
	_cancel_active_downloads()
	_extracting_tasks.clear()
	set_process(false)
	update_failed.emit(message, can_offline)


func _cancel_active_downloads() -> void:
	for slot in _slots:
		if slot.active:
			slot.http.cancel_request()
			slot.http.download_file = ""
			PackUpdaterIO.remove_if_exists(slot.download_path)
			slot.active = false
			slot.task = null
			slot.download_path = ""


func _active_download_count() -> int:
	var count := 0
	for slot in _slots:
		if slot.active:
			count += 1
	return count


func _handle_offline_or_error(reason: String) -> void:
	if _has_local_assets():
		offline_ready.emit(get_display_version())
		return
	update_failed.emit(reason, false)


func _reap_extract_worker(worker_key: String) -> void:
	if _extract_workers.has(worker_key):
		WorkerThreadPool.wait_for_task_completion(int(_extract_workers[worker_key]))
		_extract_workers.erase(worker_key)


func _wait_all_extract_workers() -> void:
	for worker_id in _extract_workers.values():
		WorkerThreadPool.wait_for_task_completion(int(worker_id))
	_extract_workers.clear()
	_extracting_tasks.clear()


func _cleanup_staged_files(pck_path: String, dlls: Dictionary) -> void:
	PackUpdaterIO.remove_if_exists(pck_path)
	for path in dlls.values():
		PackUpdaterIO.remove_if_exists(str(path))


func _advance_percent(done_bytes: float) -> float:
	var raw_pct := done_bytes / float(maxi(_queue_total_bytes, 1)) * 100.0
	return maxf(_shown_pct, clampf(raw_pct, 0.0, MAX_ACTIVE_PERCENT))


func _step_caption(percent: float) -> String:
	if percent >= ALMOST_READY_PERCENT:
		return "Almost ready"
	if _queue.size() > 1:
		return "Step %d of %d" % [mini(_completed_count + 1, _queue.size()), _queue.size()]
	return "Syncing"


func _has_local_assets() -> bool:
	for pack_file in REQUIRED_OFFLINE_PACKS:
		if not PackUpdaterIO.is_valid_pck(_data_dir.path_join(pack_file)):
			return false
	return true


func _record_pack_version(pack_id: String, version: String) -> void:
	if not (_installed.get("packs") is Dictionary):
		_installed["packs"] = {}
	(_installed["packs"] as Dictionary)[pack_id] = version
	PackUpdaterIO.write_json_file(_installed_path, _installed)


func _commit_manifest_metadata() -> void:
	var dirty := false
	if not _remote_version.is_empty() and str(_installed.get("version", "")) != _remote_version:
		_installed["version"] = _remote_version
		dirty = true
	if not _pending_etag.is_empty() and str(_installed.get("etag", "")) != _pending_etag:
		_installed["etag"] = _pending_etag
		dirty = true
	if dirty:
		PackUpdaterIO.write_json_file(_installed_path, _installed)


static func _worker_key(gen: int, pack_id: String) -> String:
	return "%d:%s" % [gen, pack_id]


static func _extract_header(headers: PackedStringArray, header_name: String) -> String:
	var prefix := header_name.to_lower() + ":"
	for raw in headers:
		if raw.to_lower().begins_with(prefix):
			return raw.substr(prefix.length()).strip_edges()
	return ""


static func _is_http_ok(result: int, code: int) -> bool:
	return result == HTTPRequest.RESULT_SUCCESS and code >= 200 and code < 300

extends Node3D
## Coffee-brewer renderer: connects to the Go backend over WebSocket, applies
## the JSON state to the scene (GPU SPH coffee fluid in the cup, water tank
## level, LEDs), and streams JPEG captures of the viewport back to the backend
## for HLS/RTSP.

@export var ws_url := "ws://127.0.0.1:9080/ws/godot"
@export var capture_every_n := 2 # capture every Nth frame at 30 fps -> 15 fps

const FLUID_SCENE := preload("res://addons/SPH_3d_fluid_simulation/fluid_simulation.tscn")
# Pool capacity. The beads-per-ml mapping below is what sets visual fill; the
# cup holds roughly 4400 beads at the rim. The budget sits above that so a
# normal brew never saturates the pool, and high enough that an overfill
# (900 ml -> 10800 beads) still has slots left to pile past the brim and
# physically run over the lip -- the overflow is real SPH beads, not a separate
# CPU effect. The old 6000 pinned at the 450 ml overfill (the cup filled the
# whole pool and the jet stopped spawning), so raising the pour needed the pool
# to grow with it or the extra volume would never be rendered.
const PARTICLE_BUDGET := 12000
const ML_PER_PARTICLE := 1.0 / 12.0 # ~0.08333 ml/bead: 32 ml espresso ~ 384 beads
const PARTICLE_SPACING_M := 0.0125 # visual diameter ~ spacing (touching beads)
const JET_JITTER := 0.01
const JET_POUR_SPEED := 0.6

var ws: WebSocketPeer
var frame_counter := 0
var connected := false
var reconnect_timer: SceneTreeTimer

var fluid: Node3D # the instanced FluidSimulation (GPU SPH)
var cup_aabb := AABB()
var cup_ready := false
var spout_runtime_created := false

var latest_state := {}
var prev_state := ""

# fps monitor -> SPH quality adaptation for llvmpipe
var fps_frames := 0
var fps_elapsed := 0.0
var quality_adapted := false
var quality_forced := false

var emit_carry := 0.0
var brewing := false
var brewing_phase := "espresso"

# Frame-time spike watch: a hitch (e.g. the synchronous viewport readback
# waiting on a heavy GPU frame) makes delta jump, and the emission code would
# otherwise inject rate*delta as one lump -> the spout visibly spurts. Track
# the worst delta since the last report so we can size the clamp.
var delta_max := 0.0

# Anomaly reaction: the backend flags an injected fault in every state push.
# The camera stays fixed; "overfill" is shown by the pour itself filling the cup
# past its brim and spilling real beads, instead of moving the view. "red_cup"
# is purely visual -- the machine brews normally but the cup renders red, so the
# camera-side detector gets a scene change to score.
var anomaly_kind := ""

# The cup's stock material lives on the one MeshInstance3D inside the Cup GLB.
# A "red_cup" fault overrides surface 0 with `cup_red_mat`; every other state
# clears the override so the cup returns to its baked white material.
var cup_mesh: MeshInstance3D = null
var cup_red_mat: StandardMaterial3D = null

# Numeric flicker probe: when /tmp/brewer_probe exists, capture the next 10
# frames and log the mean pixel difference between consecutive frames. A
# settled pool gives a near-zero diff every frame; particles blinking on/off
# makes the diff alternate high/low. Guards against judging frames by eye.
var probe_left := 0
var probe_prev: Image = null

@onready var water_col: MeshInstance3D = $TankRoot/WaterColumn
@onready var led_heating_mat: StandardMaterial3D = $LEDs/LedHeating.get_surface_override_material(0)
@onready var led_ready_mat: StandardMaterial3D = $LEDs/LedReady.get_surface_override_material(0)
@onready var led_pump_mat: StandardMaterial3D = $LEDs/LedPump.get_surface_override_material(0)
@onready var cup_volume: CSGCylinder3D = get_node_or_null("Cup/InnerCupCylinder")
@onready var base_box: CSGBox3D = get_node_or_null("CoffeeMachine/CSGBox3D")
@onready var spout: Marker3D = get_node_or_null("Spout")
@onready var camera: Camera3D = get_node_or_null("Camera3D")


func _ready() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--ws-url="):
			ws_url = a.trim_prefix("--ws-url=")
	Engine.max_fps = 30

	# water tank starts empty
	water_col.scale.y = 0.001

	_build_fluid()
	_recompute_cup()
	_recompute_base()
	_build_control()
	cup_mesh = _find_cup_mesh()

	ws = WebSocketPeer.new()
	# Each captured JPEG frame is tens of KB; the default 64 KB outbound buffer
	# overflows when a new frame is queued while the previous one is still
	# flushing, so size the queue for a few seconds of frames.
	ws.outbound_buffer_size = 16 * 1024 * 1024
	_connect()


func _process(delta: float) -> void:
	ws.poll()
	match ws.get_ready_state():
		WebSocketPeer.STATE_OPEN:
			if not connected:
				connected = true
				ws.set_no_delay(true)
				print("[brewer] connected to ", ws_url)
			_drain_packets()
			_step_fluid(delta)
			if frame_counter % 150 == 0 and fluid != null:
				print("[sph] particles: %d" % fluid.get_active_count())
			frame_counter += 1
			if frame_counter % capture_every_n == 0:
				_capture_and_send()
		WebSocketPeer.STATE_CLOSED, WebSocketPeer.STATE_CLOSING:
			if connected:
				connected = false
				print("[brewer] disconnected; reconnecting in 2s")
			_reconnect()
		_:
			pass
	_measure_initial_fps(delta)
	delta_max = maxf(delta_max, delta)
	if anomaly_kind != "" and frame_counter % 60 == 0 and camera != null:
		var p := camera.global_position
		print("[fx] anomaly=%s cam=(%.3f,%.3f,%.3f) brewing=%s" % [anomaly_kind, p.x, p.y, p.z, brewing])
	_probe_visibility()
	_probe_control()
	_probe_flash()
	_probe_jitter()
	_probe_dump()


## Numeric "are the beads actually on screen" probe. Reads the viewport back,
## downsamples hard, and counts pixels matching the warm bead palette (espresso
## 0.45/0.24/0.10, water 0.85/0.60/0.30: R>G>B with a real R-B gap). A non-zero
## count during a brew means the coffee IS rasterised (so an "invisible" report
## is occlusion, not a dead render path); ~0 in both idle and brewing means the
## beads never reach the framebuffer.
func _count_coffee_px() -> int:
	if DisplayServer.get_name() == "headless":
		return -1
	var img := get_viewport().get_texture().get_image()
	if img == null or img.is_empty():
		return -1
	img.resize(160, 90, Image.INTERPOLATE_NEAREST)
	var n := 0
	for y in 90:
		for x in 160:
			var c := img.get_pixel(x, y)
			if c.r > c.g and c.g >= c.b and c.r - c.b > 0.12 and c.g - c.b > 0.02:
				n += 1
	return n


## Decisive "are the beads on screen" test. Toggling ONLY the fluid's
## MultiMeshInstance3D off for two frames and diffing the viewport isolates
## exactly the pixels the beads own -- nothing else in the scene changes. If
## bead_pixels is ~0 while active is large, the beads are genuinely not drawn
## (occluded or the draw is dropped), regardless of what the GPU buffer holds.
## Triggered by dropping /tmp/brewer_vis; non-destructive (visibility restored).
var occl_running := false


func _probe_visibility() -> void:
	if occl_running:
		return
	var lift := FileAccess.file_exists("/tmp/brewer_lift")
	if not lift and not FileAccess.file_exists("/tmp/brewer_vis"):
		return
	DirAccess.remove_absolute("/tmp/brewer_vis")
	DirAccess.remove_absolute("/tmp/brewer_lift")
	var nocup := FileAccess.file_exists("/tmp/brewer_nocup")
	DirAccess.remove_absolute("/tmp/brewer_nocup")
	if DisplayServer.get_name() == "headless" or fluid == null:
		return
	var mmn := fluid.get_node_or_null("%MultiMeshInstance3D")
	if mmn == null:
		return
	occl_running = true
	# /tmp/brewer_nocup hides every other child of the brewer scene (cup, machine,
	# tank, LEDs) for the duration of the probe, leaving only the fluid. With the
	# beads left in their normal in-cup positions, a non-zero diff then proves
	# the usual "invisible" state is occlusion by that scene geometry.
	var hidden: Array[Node] = []
	if nocup:
		for c in get_children():
			if c != fluid and c is Node3D and c.visible:
				c.visible = false
				hidden.append(c)
	# /tmp/brewer_lift parks the ENTIRE bead cloud 0.6 m in front of the camera
	# for the duration of the probe, clear of every occluder. If the beads
	# rasterise at all they must then cover a big part of the screen, so a
	# non-zero bead_pixels with lift proves the usual "invisible" symptom is
	# occlusion (opaque cup / machine), while 0 with lift means the beads are
	# genuinely never drawn.
	var saved_xform: Transform3D = mmn.transform
	var lift_off := Vector3.ZERO
	if lift and camera != null:
		var fwd := -camera.global_transform.basis.z
		# The instance transforms already hold ABSOLUTE world positions, so the
		# node transform is an offset added on top. Recenter the cloud on a point
		# straight in front of the camera (rather than just translating the node,
		# which pushed the beads off-frame).
		var target := camera.global_position + fwd * 1.5
		var bead_center := Vector3(cup_aabb.get_center().x,
			(cup_aabb.position.y + cup_aabb.end.y) * 0.5, cup_aabb.get_center().z)
		lift_off = target - bead_center
		mmn.global_position = lift_off
	await RenderingServer.frame_post_draw
	var active: int = fluid.get_active_count()
	var a := get_viewport().get_texture().get_image()
	mmn.visible = false
	await RenderingServer.frame_post_draw
	await RenderingServer.frame_post_draw
	var b := get_viewport().get_texture().get_image()
	mmn.visible = true
	mmn.transform = saved_xform
	for c in hidden:
		c.visible = true
	var changed := -1
	if a != null and b != null and not a.is_empty() and not b.is_empty():
		a.resize(160, 90, Image.INTERPOLATE_NEAREST)
		b.resize(160, 90, Image.INTERPOLATE_NEAREST)
		changed = 0
		for y in 90:
			for x in 160:
				var ca := a.get_pixel(x, y)
				var cb := b.get_pixel(x, y)
				if absf(ca.r - cb.r) + absf(ca.g - cb.g) + absf(ca.b - cb.b) > 0.10:
					changed += 1
	var inst0: Dictionary = fluid.debug_instance(0)
	var vcount := -1
	if mmn.multimesh != null:
		vcount = mmn.multimesh.visible_instance_count
	print("[vis] lift=%s nocup=%s active=%d vis_inst=%d inst0=(%.2f,%.2f,%.2f) lift_off=(%.2f,%.2f,%.2f) bead_pixels=%d/14400 -> beads %s on screen" % [
		str(lift), str(nocup), active, vcount,
		inst0.get("pos", Vector3.ZERO).x, inst0.get("pos", Vector3.ZERO).y, inst0.get("pos", Vector3.ZERO).z,
		lift_off.x, lift_off.y, lift_off.z,
		changed, ("ARE" if changed > 8 else "are NOT")])
	occl_running = false


## Control experiment. A second, completely independent MultiMeshInstance3D is
## built at runtime with 64 CPU-placed spheres using the SAME material setup as
## the fluid beads, but driven entirely through MultiMesh.set_instance_transform
## -- no compute shader, no RenderingDevice buffer. Dropping /tmp/brewer_ctrl
## parks it as a grid 1.2 m in front of the camera, captures, hides it, captures
## again, and diffs. If this control DOES show up (non-zero control_pixels) while
## the identical-looking fluid beads do not, the MultiMesh render path is fine
## and the fault is specific to the compute-shader-written fluid buffer.
var ctrl_mm: MultiMeshInstance3D
var ctrl_running := false


func _build_control() -> void:
	var mmi := MultiMeshInstance3D.new()
	mmi.name = "ControlBeads"
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.use_colors = true
	mm.instance_count = 64
	var sphere := SphereMesh.new()
	sphere.radius = 0.03
	sphere.height = 0.06
	sphere.radial_segments = 12
	sphere.rings = 6
	var mat := StandardMaterial3D.new()
	mat.vertex_color_use_as_albedo = true
	sphere.material = mat
	mm.mesh = sphere
	for i in 64:
		var gx := (float(i % 8) - 3.5) * 0.18
		var gy := (float(i / 8) - 3.5) * 0.18
		mm.set_instance_transform(i, Transform3D(Basis(), Vector3(gx, gy, 0.0)))
		mm.set_instance_color(i, Color(0.9, 0.2, 0.05))
	mmi.multimesh = mm
	mmi.visible = false
	add_child(mmi)
	ctrl_mm = mmi


func _probe_control() -> void:
	if ctrl_running or not FileAccess.file_exists("/tmp/brewer_ctrl"):
		return
	DirAccess.remove_absolute("/tmp/brewer_ctrl")
	if DisplayServer.get_name() == "headless" or camera == null or ctrl_mm == null:
		return
	ctrl_running = true
	var fwd := -camera.global_transform.basis.z
	ctrl_mm.global_position = camera.global_position + fwd * 1.2
	ctrl_mm.visible = true
	await RenderingServer.frame_post_draw
	var a := get_viewport().get_texture().get_image()
	ctrl_mm.visible = false
	await RenderingServer.frame_post_draw
	await RenderingServer.frame_post_draw
	var b := get_viewport().get_texture().get_image()
	var changed := -1
	if a != null and b != null and not a.is_empty() and not b.is_empty():
		a.resize(160, 90, Image.INTERPOLATE_NEAREST)
		b.resize(160, 90, Image.INTERPOLATE_NEAREST)
		changed = 0
		for y in 90:
			for x in 160:
				var ca := a.get_pixel(x, y)
				var cb := b.get_pixel(x, y)
				if absf(ca.r - cb.r) + absf(ca.g - cb.g) + absf(ca.b - cb.b) > 0.10:
					changed += 1
	print("[ctrl] control_pixels=%d/14400 -> control MultiMesh %s rasterised" % [
		changed, ("IS" if changed > 8 else "is NOT")])
	ctrl_running = false


func _probe_flash() -> void:
	if probe_left <= 0:
		if not FileAccess.file_exists("/tmp/brewer_probe"):
			return
		DirAccess.remove_absolute("/tmp/brewer_probe")
		probe_left = 10
		probe_prev = null
		print("[probe] burst start (active=%d)" % fluid.get_active_count())
	if DisplayServer.get_name() == "headless":
		probe_left = 0
		return
	var mm := get_node_or_null("%MultiMeshInstance3D")
	var vis: int = -1
	if mm != null and mm.multimesh != null:
		vis = mm.multimesh.visible_instance_count
	var img := get_viewport().get_texture().get_image()
	var err := -1.0
	if img != null and not img.is_empty():
		if probe_prev != null:
			err = float(img.compute_image_metrics(probe_prev.duplicate(), true).get("mean", -1.0))
		probe_prev = img
	print("[probe] n=%d active=%d vis=%d mean_err=%.5f" % [probe_left, fluid.get_active_count(), vis, err])
	probe_left -= 1


## Frame-to-frame bead motion probe, triggered by /tmp/brewer_jitter. Samples the
## pool positions on consecutive frames and reports mean/max per-bead
## displacement and the fraction that moved > 0.1 mm. If the pool is settled yet
## the render shimmers, displacement is ~0 and the flicker is depth z-fighting
## between touching spheres; if the beads move a sizeable fraction of their 18 mm
## radius every frame, the sim itself jitters (instability) and damping/pressure
## is the lever.
var jitter_running := false


func _probe_jitter() -> void:
	if jitter_running or not FileAccess.file_exists("/tmp/brewer_jitter"):
		return
	DirAccess.remove_absolute("/tmp/brewer_jitter")
	if DisplayServer.get_name() == "headless" or fluid == null:
		return
	jitter_running = true
	const PAIRS := 8
	var sum_mean := 0.0
	var max_move := 0.0
	var moved := 0
	var counted := 0
	var n := 0
	var prev: PackedVector3Array = fluid.debug_pool_positions()
	# rendered ground truth (MultiMesh buffer), diffed in parallel with the SPH
	# positions so a stale readback can't masquerade as a frozen pool
	var sum_mm := 0.0
	var max_mm := 0.0
	var prev_mm: PackedVector3Array = fluid.debug_instance_positions()
	for _k in PAIRS:
		await RenderingServer.frame_post_draw
		var cur: PackedVector3Array = fluid.debug_pool_positions()
		var cur_mm: PackedVector3Array = fluid.debug_instance_positions()
		if prev.size() == cur.size() and not cur.is_empty():
			n = cur.size()
			var frame_sum := 0.0
			for i in n:
				var d: float = (cur[i] - prev[i]).length()
				frame_sum += d
				max_move = maxf(max_move, d)
				if d > 0.0001:
					moved += 1
			sum_mean += frame_sum / float(n)
			counted += n
		if prev_mm.size() == cur_mm.size() and not cur_mm.is_empty():
			var ms := 0.0
			for i in cur_mm.size():
				var d: float = (cur_mm[i] - prev_mm[i]).length()
				ms += d
				max_mm = maxf(max_mm, d)
			sum_mm += ms / float(cur_mm.size())
		prev = cur
		prev_mm = cur_mm
	print("[jitter] pool=%d pairs=%d sph_mean=%.5f sph_max=%.5f mm_mean=%.5f mm_max=%.5f moved>0.1mm=%.1f%% (bead radius=%.3f)" % [
		n, PAIRS, sum_mean / float(PAIRS), max_move,
		sum_mm / float(PAIRS), max_mm,
		100.0 * float(moved) / maxf(float(counted), 1.0), fluid.radius])
	jitter_running = false


## Dumps the settled pool's bead centres to /tmp/brewer_pool.csv when
## /tmp/brewer_dump appears, for offline nearest-neighbour analysis. If many
## centres sit closer than 2*radius apart the rendered spheres interpenetrate,
## and their coincident surfaces z-fight -- the flicker is then geometric, not
## motion, and shrinking the visual sphere is the fix.
var dump_running := false


func _probe_dump() -> void:
	if dump_running or not FileAccess.file_exists("/tmp/brewer_dump"):
		return
	DirAccess.remove_absolute("/tmp/brewer_dump")
	if DisplayServer.get_name() == "headless" or fluid == null:
		return
	dump_running = true
	var pts: PackedVector3Array = fluid.debug_pool_positions()
	var f := FileAccess.open("/tmp/brewer_pool.csv", FileAccess.WRITE)
	if f != null:
		for p in pts:
			f.store_line("%.6f,%.6f,%.6f" % [p.x, p.y, p.z])
		f.close()
	print("[dump] wrote %d pool positions (radius=%.4f, spacing=2r=%.4f)" % [
		pts.size(), fluid.radius, fluid.radius * 2.0])
	dump_running = false


func _connect() -> void:
	var err := ws.connect_to_url(ws_url)
	if err != OK:
		push_error("[brewer] connect_to_url failed: %s" % err)
		_reconnect()


func _reconnect() -> void:
	if reconnect_timer == null or reconnect_timer.time_left <= 0.0:
		reconnect_timer = get_tree().create_timer(2.0)
		reconnect_timer.timeout.connect(_connect)


func _drain_packets() -> void:
	while ws.get_available_packet_count() > 0:
		var pkt := ws.get_packet()
		if pkt.is_empty():
			continue
		if ws.was_string_packet():
			var text := pkt.get_string_from_utf8()
			var data = JSON.parse_string(text)
			if typeof(data) == TYPE_DICTIONARY:
				_apply_state(data)


# --- GPU fluid plumbing -----------------------------------------------------

## The Cup GLB has a single MeshInstance3D carrying its stock white material;
## find it by walking the subtree so the tint does not depend on the importer's
## generated node names. The CSG helper nodes (InnerCupCylinder, CSGBox3D) are
## not MeshInstance3D, so they are skipped.
func _find_cup_mesh() -> MeshInstance3D:
	var cup := get_node_or_null("Cup")
	if cup == null:
		return null
	return _first_mesh_instance(cup)


func _first_mesh_instance(n: Node) -> MeshInstance3D:
	if n is MeshInstance3D and (n as MeshInstance3D).mesh != null:
		return n
	for c in n.get_children():
		var found := _first_mesh_instance(c)
		if found != null:
			return found
	return null


## Apply or clear the red-cup override for the current anomaly flag.
func _apply_cup_tint() -> void:
	if cup_mesh == null:
		return
	if anomaly_kind == "red_cup":
		if cup_red_mat == null:
			cup_red_mat = StandardMaterial3D.new()
			cup_red_mat.albedo_color = Color(0.72, 0.05, 0.05)
			cup_red_mat.roughness = 0.35
		cup_mesh.set_surface_override_material(0, cup_red_mat)
	else:
		cup_mesh.set_surface_override_material(0, null)


func _build_fluid() -> void:
	var f := FLUID_SCENE.instantiate()
	f.name = "FluidSimulation"
	fluid = f
	add_child(f)
	# Keep the addon's pool capacity in sync with PARTICLE_BUDGET (its export
	# defaults to 3300); the setter reallocates the buffers.
	f.count = PARTICLE_BUDGET
	# ensure the addon sees its unique children
	f.get_node("%MultiMeshInstance3D")
	f.set_particles()
	f.configure_cup(0.0, 0.0, 0.5, 0.0, 1.0)


## Derives the cup's inner cylinder (the InnerCupCylinder CSG node) and feeds
## it to the solver. The sim's SDF is open at the top, so the cylinder's top
## edge is just the spill level (rim), not a wall. Re-checks periodically so
## the cylinder can be moved in the editor.
func _recompute_cup() -> void:
	var cv := cup_volume
	if cv == null:
		return
	var t := cv.global_transform
	var s := t.basis.get_scale()
	var radius := cv.radius * maxf(s.x, s.z)
	var height := cv.height * s.y
	# AABB.position is the MIN corner, so x/z must be pulled back by the radius
	# to leave the box centered on the cylinder's origin (y already subtracts
	# half-height for the same reason). With the un-shifted version,
	# aabb.get_center() returned origin + radius on both x and z, so the solver
	# cup sat one radius off the real cup and the spout poured onto its rim.
	var aabb := AABB(
		Vector3(t.origin.x - radius, t.origin.y - height * 0.5, t.origin.z - radius),
		Vector3(radius * 2.0, height, radius * 2.0))
	var changed := cup_aabb != aabb
	cup_aabb = aabb
	cup_ready = true
	# If the scene lost its Spout node (e.g. an editor save from memory), create
	# one and auto-aim it at the cup so the stream still pours in.
	if spout == null:
		spout = Marker3D.new()
		spout.name = "Spout"
		add_child(spout)
		spout_runtime_created = true
	if spout_runtime_created:
		spout.global_position = Vector3(aabb.get_center().x, aabb.end.y + 0.35, aabb.get_center().z)
	if fluid != null:
		var cy := aabb.get_center().y
		fluid.configure_cup(
			aabb.get_center().x, aabb.get_center().z,
			aabb.size.x * 0.5, aabb.position.y, aabb.end.y)
	var off := Vector2(aabb.get_center().x - spout.global_position.x, aabb.get_center().z - spout.global_position.z)
	if off.length() > aabb.size.x * 0.5 * 2.0:
		print("[brewer] WARNING: spout is %.2f m off cup center; stream may miss the cup" % off.length())


## Feeds the solver the machine base the cup stands on, so spilled beads land
## on its top face instead of free-falling through the machine and being culled
## below it. The floor is the top of the CSGBox3D under CoffeeMachine: its world
## AABB max Y. The solver's slab is a rectangle centered on the cup's vertical
## axis, so the half-extents are the farthest the box reaches from the cup
## centre in x/z -- that way the whole top is covered even when the box is not
## exactly centered under the cup. Re-checks periodically like _recompute_cup,
## so the box can be moved in the editor.
func _recompute_base() -> void:
	if fluid == null:
		return
	if base_box == null:
		fluid.disable_base()
		return
	# World AABB of the box from its 8 scaled local corners (the box basis can
	# be non-uniformly scaled/rotated, so the corners must go through the
	# transform rather than using size alone).
	var t := base_box.global_transform
	var hs := base_box.size * 0.5
	var mn := Vector3.INF
	var mx := -Vector3.INF
	for sx in [-1.0, 1.0]:
		for sy in [-1.0, 1.0]:
			for sz in [-1.0, 1.0]:
				var corner: Vector3 = t * Vector3(hs.x * sx, hs.y * sy, hs.z * sz)
				mn = mn.min(corner)
				mx = mx.max(corner)
	var cx := cup_aabb.get_center().x
	var cz := cup_aabb.get_center().z
	var hx := maxf(absf(mx.x - cx), absf(mn.x - cx))
	var hz := maxf(absf(mx.z - cz), absf(mn.z - cz))
	fluid.configure_base(mx.y, hx, hz)


func _step_fluid(delta: float) -> void:
	if not cup_ready or fluid == null:
		return
	var st: String = str(latest_state.get("state", ""))
	brewing = st.begins_with("BREWING_") and latest_state.get("pump_active", false)
	brewing_phase = str(latest_state.get("phase", "espresso"))

	if brewing:
		var rate := float(latest_state.get("flow_rate_ml_s", 0.0))
		# Clamp the emission delta: a hitch would otherwise inject rate*delta
		# in a single lump and the spout visibly spurts. Capping at 50 ms keeps
		# emission smooth (<= ~22 beads/frame) without starving a long brew.
		emit_carry += rate / ML_PER_PARTICLE * minf(delta, 0.05)
		var to_spawn := int(emit_carry)
		emit_carry -= float(to_spawn)
		if to_spawn > 0:
			fluid.spawn(to_spawn, spout.global_position, JET_JITTER, JET_POUR_SPEED,
				1.0 if brewing_phase == "water" else 0.0)
	# Clamp delta so a stalled frame doesn't over-integrate the sim. The explicit
	# pressure integration needs dt below the CFL limit (~0.4*h/c_s). With the
	# stiffened EOS (pressure_multiply=4 -> c_s=2) and h=0.077 the limit is
	# ~0.015 s; a single 30 fps step (0.033 s) is ~2x over budget, so a filling
	# pool overshoots every contact and boils. Split it into 4 to stay stable.
	const SUBSTEPS := 4
	var sdt := minf(delta, 0.1) / float(SUBSTEPS)
	for _i in SUBSTEPS:
		fluid.sim_step(sdt)
	if frame_counter % 120 == 0:
		_recompute_cup()
		_recompute_base()
		var s: Dictionary = fluid.debug_stats()
		if not s.is_empty():
			print("[fluid] fps=%.1f dt_max=%.3f active=%d jets=%d pool=%d dead=%d spill=%d y:%.2f..%.2f fill=%.0f%% hist=%s v_avg=%.3f v_max=%.2f rho=%.0f/%.0f..%.0f (rest %.0f) spout=(%.2f,%.2f,%.2f) cup=(cx=%.2f cz=%.2f r=%.2f b=%.2f rim=%.2f) floor=(y=%.2f hx=%.2f hz=%.2f)" % [
				Engine.get_frames_per_second(), delta_max,
				s.active, s.jets, s.pool, s.dead, s.spill, s.min_y, s.max_y, s.fill * 100.0, s.hist,
				s.speed_avg, s.speed_max, s.dens_avg, s.dens_min, s.dens_max, s.dens_rest,
				s.spout[0], s.spout[1], s.spout[2],
				s.cup.cx, s.cup.cz, s.cup.r, s.cup.bottom, s.cup.rim,
				fluid.floor_y, fluid.floor_hx, fluid.floor_hz])
		# Ground-truth render check: what the renderer will actually draw for the
		# first bead vs. what the SPH buffer says. If inst0 is (0,0,0)/transparent
		# while active>0, the GPU multimesh write is being clobbered by Godot.
		var mi: Dictionary = fluid.debug_instance(0)
		if not mi.is_empty():
			var vis := -1
			var mmn := fluid.get_node_or_null("%MultiMeshInstance3D")
			if mmn != null and mmn.multimesh != null:
				vis = mmn.multimesh.visible_instance_count
			var aabb := AABB()
			var gp := Vector3.ZERO
			var mvis := false
			var mlayers := 0
			if mmn != null and mmn.multimesh != null:
				aabb = mmn.multimesh.custom_aabb
				gp = mmn.global_position
				mvis = mmn.visible
				mlayers = mmn.layers
			print("[mm] inst0 pos=(%.2f,%.2f,%.2f) col=(%.2f,%.2f,%.2f,%.2f) vis=%d active=%d node_visible=%s layers=%d gp=(%.2f,%.2f,%.2f) aabb=(%.2f,%.2f,%.2f sz %.2f,%.2f,%.2f) cam_mask=%d coffee_px=%d" % [
				mi.pos.x, mi.pos.y, mi.pos.z, mi.col.r, mi.col.g, mi.col.b, mi.col.a,
				vis, s.active, str(mvis), mlayers, gp.x, gp.y, gp.z,
				aabb.position.x, aabb.position.y, aabb.position.z,
				aabb.size.x, aabb.size.y, aabb.size.z,
				0 if camera == null else camera.cull_mask, _count_coffee_px()])
		delta_max = 0.0


func _measure_initial_fps(delta: float) -> void:
	fps_elapsed += delta
	fps_frames += 1
	if fps_elapsed < 2.0:
		return
	var fps := float(fps_frames) / fps_elapsed
	if not quality_adapted:
		print("[brewer] initial fps: %.1f" % fps)
	quality_adapted = true
	fps_elapsed = 0.0
	fps_frames = 0
	# llvmpipe: GPU SPH is heavy; if the STREAM fps (rendered fps / capture
	# cadence) sags too low we can't easily resize the pool live, so just log it.
	var stream_fps := fps / float(capture_every_n)
	if stream_fps < 8.0:
		print("[brewer] low stream fps: %.1f (SPH pool is fixed at %d)" % [stream_fps, PARTICLE_BUDGET])


func _apply_state(d: Dictionary) -> void:
	var water: float = clampf(float(d.get("water_tank", 0.0)), 0.0, 1.0)
	water_col.scale.y = water
	water_col.position.y = 0.10 * water # keep the column rooted in the tank

	led_heating_mat.emission_energy_multiplier = 3.0 if d.get("heating_led", false) else 0.0
	led_ready_mat.emission_energy_multiplier = 3.0 if d.get("ready_led", false) else 0.0
	led_pump_mat.emission_energy_multiplier = 3.0 if d.get("pump_active", false) else 0.0

	latest_state = d
	anomaly_kind = str(d.get("anomaly", ""))
	_apply_cup_tint()
	var st: String = str(d.get("state", ""))
	if prev_state.begins_with("BREWING_") and not st.begins_with("BREWING_"):
		# brew ended (READY / HEATING / ERROR): the backend resets the level, so
		# visibly empty the cup.
		if fluid != null:
			fluid.clear()
	elif st.begins_with("BREWING_") and not prev_state.begins_with("BREWING_"):
		# a new brew interrupts a drain: clear leftovers and pour fresh
		if fluid != null:
			fluid.clear()
	prev_state = st


func _capture_and_send() -> void:
	if DisplayServer.get_name() == "headless":
		return # dummy renderer has no viewport image
	var img := get_viewport().get_texture().get_image()
	if img == null or img.is_empty():
		return
	var jpg := img.save_jpg_to_buffer(0.8)
	ws.send(jpg) # one binary message = one JPEG frame

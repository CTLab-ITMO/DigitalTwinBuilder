@tool
extends Node3D
## GPU SPH liquid for the coffee brewer. Pool-based: particles are spawned by
## the host (spout emission), simulated on the GPU (compute shader), rendered
## via MultiMesh, and killed when they spill/escape. The cup collision is an
## analytic SDF passed as push constants (no bake step).

var profiler_mode := false
@export
var radius: float = 0.018
@export
var smoothing_radius: float = 0.077
## Target particle spacing at rest (metres). 0 = auto (beads just touching,
## i.e. 2*radius). This sets the rest density rho0 of the pressure EOS
## P = max(0, (rho - rho0) * pressure_multiply); a larger spacing gives a
## lighter, taller pool, a smaller one packs the fluid tighter.
@export
var rest_spacing: float = 0.0
@export
var count: int = 3300:
	set(val):
		count = val
		set_particles()

var spacing = 10:
	set(val):
		spacing = val
		set_particles()

var shader_local_size = 256

@export
var viscosity_multiplier: float = 20

var int_size = 4
var hash_oversizing = 2

@export
var length = 4.0:
	set(val):
		length = val
		set_multimesh_aabb()

@export
var width = 2.0:
	set(val):
		width = val
		set_multimesh_aabb()

@export
var height = 2.0:
	set(val):
		height = val
		set_multimesh_aabb()

var positions: PackedVector4Array = []
var velocity: PackedVector4Array = []
var pipeline: RID
var sum_pipeline: RID
var uniform_set: RID
var first_step_sum_uniform_set: RID
var second_step_sum_uniform_set: RID

## Gravity sets the fluid's weight; the pool's hydrostatic compression is
## roughly gravity * pool_depth / pressure_multiply. Too-soft pressure at high
## gravity over-compresses the bottom layer until the beads interpenetrate --
## overlapping sphere surfaces then z-fight and the front bead's outline eats
## into its neighbours, so the settled pool flickers and looks shrunken.
## Lighten gravity and stiffen the EOS so the pool stays within a few percent
## of rest density (no interpenetration).
var gravity: float = 1.5
var default_density: float = 1.0
var pressure_multiply: float = 4.0
var damping: float = 3.0

var rd := RenderingServer.get_rendering_device()

var hash_count: PackedInt32Array
var pref_sum_hash_count: PackedInt32Array
var hash_indexes: PackedInt32Array

# pool state (CPU mirror of the GPU active count)
var active_count := 0
var prev_active_count := 0 # pool size before this frame's spawns (shader init range)
var positions_rid: RID # GPU positions buffer (debug readback)
var velocity_rid: RID
var density_rid: RID
var mm_rd_rid: RID # MultiMesh GPU buffer the compute shader writes instance transforms into

## Reads back the GPU particle buffer and returns aggregate stats for debugging.
## Speed is the non-visual proxy for "bouncing": a settled pool has near-zero
## average speed, an agitated one stays high. Density is read for pool
## particles only (jets are not in the spatial hash, so their slot is stale).
func debug_stats() -> Dictionary:
	if not positions_rid.is_valid():
		return {}
	var n := mini(active_count, count)
	var raw := rd.buffer_get_data(positions_rid, 0, n * 16)
	var vraw := rd.buffer_get_data(velocity_rid, 0, n * 16)
	var draw := rd.buffer_get_data(density_rid, 0, n * 4) if density_rid.is_valid() else PackedByteArray()
	var min_y := INF
	var max_y := -INF
	var min_r2 := INF
	var jets := 0
	var pool := 0
	var dead := 0
	# Pool particles outside the cup wall: those have run over the lip during an
	# overfill (the cup top is open), i.e. visible spillage.
	var spill := 0
	var speed_sum := 0.0
	var speed_max := 0.0
	var dens_sum := 0.0
	var dens_min := INF
	var dens_max := -INF
	# Histogram of pool height (4 bins bottom->rim). A settled pool is bottom
	# heavy; particles stuck up the walls show up in the upper bins.
	var hist := PackedInt32Array([0, 0, 0, 0])
	for i in n:
		var w := raw.decode_float(i * 16 + 12)
		# w==0 slots are dead but still sit inside [0, active_count); their
		# position/velocity/density are stale, so counting them made max_y,
		# min_r and the density range meaningless (e.g. max_y above the rim).
		if w < 0.5:
			dead += 1
			continue
		var vx := vraw.decode_float(i * 16)
		var vy := vraw.decode_float(i * 16 + 4)
		var vz := vraw.decode_float(i * 16 + 8)
		var sp := sqrt(vx * vx + vy * vy + vz * vz)
		if w >= 1.5:
			# ballistic jet: still at the spout, above the rim, not part of the
			# pool -- including it made max_y (and thus "fill") read 100%.
			jets += 1
			continue
		pool += 1
		var x := raw.decode_float(i * 16)
		var y := raw.decode_float(i * 16 + 4)
		var z := raw.decode_float(i * 16 + 8)
		min_y = minf(min_y, y)
		max_y = maxf(max_y, y)
		if cup_rim > cup_bottom:
			var b := int(clampf((y - cup_bottom) / (cup_rim - cup_bottom), 0.0, 0.999) * 4.0)
			hist[b] += 1
		var dx := x - cup_cx
		var dz := z - cup_cz
		var r2 := dx * dx + dz * dz
		min_r2 = minf(min_r2, r2)
		if r2 > cup_r * cup_r:
			spill += 1
		speed_sum += sp
		speed_max = maxf(speed_max, sp)
		if not draw.is_empty():
			var d := draw.decode_float(i * 4)
			dens_sum += d
			dens_min = minf(dens_min, d)
			dens_max = maxf(dens_max, d)
	# How full the cup is, as a fraction of the rim-to-bottom span.
	var fill := 0.0
	if is_finite(max_y) and cup_rim > cup_bottom:
		fill = clampf((max_y - cup_bottom) / (cup_rim - cup_bottom), 0.0, 1.0)
	return {
		"active": active_count, "jets": jets, "pool": pool, "dead": dead,
		"min_y": min_y, "max_y": max_y, "fill": fill, "hist": hist,
		"min_r": sqrt(min_r2), "spill": spill,
		"speed_avg": speed_sum / maxf(pool, 1.0), "speed_max": speed_max,
		"dens_avg": dens_sum / maxf(pool, 1), "dens_min": dens_min,
		"dens_max": dens_max, "dens_rest": default_density,
		"cup": {"cx": cup_cx, "cz": cup_cz, "r": cup_r,
			"bottom": cup_bottom, "rim": cup_rim},
		"spout": [jet_spawn.x, jet_spawn.y, jet_spawn.z],
	}

## Reads back instance `i` straight from the MultiMesh GPU buffer -- the exact
## transform+colour the rasteriser will use this frame. If this disagrees with
## debug_stats() (which reads the SPH positions buffer), e.g. every translation
## is (0,0,0) while the sim has real positions, then Godot is re-uploading the
## CPU-side identity transforms over the compute shader's writes, and the beads
## all collapse to the world origin (off-camera) -- appearing "not rendered".
func debug_instance(i: int) -> Dictionary:
	if not mm_rd_rid.is_valid() or i < 0 or i >= count:
		return {}
	var stride := 64 # 16 floats (3x vec4 transform + vec4 colour)
	var raw := rd.buffer_get_data(mm_rd_rid, i * stride, stride)
	if raw.size() < stride:
		return {}
	return {
		"pos": Vector3(raw.decode_float(12), raw.decode_float(28), raw.decode_float(44)),
		"col": Color(raw.decode_float(48), raw.decode_float(52),
			raw.decode_float(56), raw.decode_float(60)),
	}


## Snapshot of the settled pool particles' positions (w in [0.5, 1.5)); jets and
## dead slots are skipped so two consecutive snapshots line up index-for-index.
## Diffing two snapshots gives frame-to-frame bead motion, the direct proxy for
## visible "flicker": ~0 means the pool is frozen (so any shimmer is depth
## z-fighting between touching spheres), non-zero means the sim itself jitters.
func debug_pool_positions() -> PackedVector3Array:
	var out := PackedVector3Array()
	if not positions_rid.is_valid():
		return out
	var n := mini(active_count, count)
	var raw := rd.buffer_get_data(positions_rid, 0, n * 16)
	for i in n:
		var w := raw.decode_float(i * 16 + 12)
		if w < 0.5 or w >= 1.5:
			continue
		out.append(Vector3(
			raw.decode_float(i * 16), raw.decode_float(i * 16 + 4),
			raw.decode_float(i * 16 + 8)))
	return out


## Instance translations the rasteriser will draw this frame, read straight from
## the MultiMesh GPU buffer (16 floats/instance: origin at floats 3/7/11). This
## is the rendered ground truth: if it differs frame-to-frame while
## debug_pool_positions() is frozen, the SPH-buffer readback was stale and the
## visible motion is real; if both are frozen, the flicker is z-fighting.
func debug_instance_positions() -> PackedVector3Array:
	var out := PackedVector3Array()
	if not mm_rd_rid.is_valid():
		return out
	var n := mini(active_count, count)
	var raw := rd.buffer_get_data(mm_rd_rid, 0, n * 64)
	for i in n:
		out.append(Vector3(
			raw.decode_float(i * 64 + 12), raw.decode_float(i * 64 + 28),
			raw.decode_float(i * 64 + 44)))
	return out


# cup geometry (set by configure_cup, host-side)
var cup_cx := 0.0
var cup_cz := 0.0
var cup_r := 0.5
var cup_bottom := 0.0
var cup_rim := 1.0

# Base slab the cup stands on (set by configure_base). A bead that runs over
# the lip lands on this top face and piles there instead of free-falling
# through the machine base and being culled below it. Disabled by default so a
# scene without a base behaves exactly as before.
const FLOOR_DISABLED := -1.0e9
var floor_y := FLOOR_DISABLED
var floor_hx := 0.0
var floor_hz := 0.0

# spout + jet parameters
var jet_spawn := Vector3(0, 2, 0)
var jitter := 0.01
var jet_pour_speed := 0.6
var phase := 0.0 # 0 espresso, 1 water

func _ready() -> void:
	if profiler_mode:
		rd = RenderingServer.create_local_rendering_device()
	set_particles()
	rebuild_buffers()

func _process(delta: float) -> void:
	pass

func set_particles():
	positions.clear()
	velocity.clear()
	for i in range(count):
		positions.append(Vector4(0, 0, 0, 0)) # dead
		velocity.append(Vector4(0, 0, 0, 0))
	rebuild_buffers()

func params_to_byte_array(params):
	var data: PackedByteArray
	for x in params:
		if x is int:
			var dop: PackedInt32Array = [x]
			data.append_array(dop.to_byte_array())
		else:
			var dop: PackedFloat32Array = [x]
			data.append_array(dop.to_byte_array())
	return data

func sim_step(delta):
	if active_count <= 0:
		return
	var global_size = (count / shader_local_size) + 1
	var hash_size = ((count * hash_oversizing) / shader_local_size) + 1

	var compute_list = rd.compute_list_begin()
	rd.compute_list_bind_compute_pipeline(compute_list, pipeline)
	rd.compute_list_bind_uniform_set(compute_list, uniform_set, 0)
	var data
	var params = [0, radius, smoothing_radius, gravity, default_density, pressure_multiply, damping,
		count, count * hash_oversizing, 1.0, delta, length, width, height, viscosity_multiplier,
		phase, prev_active_count, jet_spawn.x, jet_spawn.y, jet_spawn.z,
		cup_cx, cup_cz, cup_r, cup_bottom, cup_rim,
		active_count, jitter, jet_pour_speed,
		floor_y, floor_hx, floor_hz, 0.0]

	# spawn pass: initialize any newly-activated slots (jets at the spout)
	params[0] = 7
	data = params_to_byte_array(params)
	rd.compute_list_set_push_constant(compute_list, data, data.size())
	rd.compute_list_dispatch(compute_list, global_size, 1, 1)
	rd.compute_list_add_barrier(compute_list)

	params[0] = 0
	data = params_to_byte_array(params)
	rd.compute_list_set_push_constant(compute_list, data, data.size())
	rd.compute_list_dispatch(compute_list, hash_size, 1, 1)
	rd.compute_list_add_barrier(compute_list)

	params[0] = 1
	data = params_to_byte_array(params)
	rd.compute_list_set_push_constant(compute_list, data, data.size())
	rd.compute_list_dispatch(compute_list, global_size, 1, 1)
	rd.compute_list_add_barrier(compute_list)

	rd.compute_list_bind_compute_pipeline(compute_list, sum_pipeline)
	var step = 1
	var ln = count * hash_oversizing * 2
	var i = 1
	while step < ln:
		if i % 2:
			rd.compute_list_bind_uniform_set(compute_list, first_step_sum_uniform_set, 0)
		else:
			rd.compute_list_bind_uniform_set(compute_list, second_step_sum_uniform_set, 0)
		i += 1
		data = params_to_byte_array([step, 0, 0, 0])
		rd.compute_list_set_push_constant(compute_list, data, data.size())
		rd.compute_list_dispatch(compute_list, hash_size, 1, 1)
		rd.compute_list_add_barrier(compute_list)
		step *= 2

	rd.compute_list_bind_compute_pipeline(compute_list, pipeline)
	rd.compute_list_bind_uniform_set(compute_list, uniform_set, 0)

	params[0] = 2
	data = params_to_byte_array(params)
	rd.compute_list_set_push_constant(compute_list, data, data.size())
	rd.compute_list_dispatch(compute_list, global_size, 1, 1)
	rd.compute_list_add_barrier(compute_list)

	params[0] = 4
	data = params_to_byte_array(params)
	rd.compute_list_set_push_constant(compute_list, data, data.size())
	rd.compute_list_dispatch(compute_list, global_size, 1, 1)
	rd.compute_list_add_barrier(compute_list)

	params[0] = 5
	data = params_to_byte_array(params)
	rd.compute_list_set_push_constant(compute_list, data, data.size())
	rd.compute_list_dispatch(compute_list, global_size, 1, 1)
	rd.compute_list_add_barrier(compute_list)

	params[0] = 6
	data = params_to_byte_array(params)
	rd.compute_list_set_push_constant(compute_list, data, data.size())
	rd.compute_list_dispatch(compute_list, global_size, 1, 1)
	rd.compute_list_add_barrier(compute_list)

	rd.compute_list_end()

	# this frame's spawn range is now initialized; next frame only new slots get
	# the spout treatment.
	prev_active_count = active_count

# --- pool API ---------------------------------------------------------------

func get_active_count() -> int:
	return active_count

## Pushes every instance off-screen, straight in the GPU buffer. clear() calls
## this so the cup visibly empties.
##
## Do NOT hide dead slots by changing MultiMesh.visible_instance_count (or by
## calling set_instance_transform) instead. Doing that marks Godot's CPU-side
## instance cache dirty, and the next frame it re-uploads the cache -- identity
## basis / stale origins -- over the buffer the compute shader just wrote, so
## every bead collapses to the origin and the pool renders empty. That was the
## "whole cup flickers on and off during filling" bug: _sync_visible() rewrote
## visible_instance_count every frame while pouring (active_count grows), which
## re-uploaded the cache on alternate frames. Keep rendering purely GPU-driven:
## visible_instance_count is set once to `count` at rebuild and never touched.
func _park_all() -> void:
	if not mm_rd_rid.is_valid():
		return
	var global_size = (count / shader_local_size) + 1
	var params = [8, radius, smoothing_radius, gravity, default_density, pressure_multiply, damping,
		count, count * hash_oversizing, 1.0, 0.0, length, width, height, viscosity_multiplier,
		phase, 0, jet_spawn.x, jet_spawn.y, jet_spawn.z,
		cup_cx, cup_cz, cup_r, cup_bottom, cup_rim,
		0, jitter, jet_pour_speed,
		floor_y, floor_hx, floor_hz, 0.0]
	var compute_list = rd.compute_list_begin()
	rd.compute_list_bind_compute_pipeline(compute_list, pipeline)
	rd.compute_list_bind_uniform_set(compute_list, uniform_set, 0)
	var data = params_to_byte_array(params)
	rd.compute_list_set_push_constant(compute_list, data, data.size())
	rd.compute_list_dispatch(compute_list, global_size, 1, 1)
	rd.compute_list_add_barrier(compute_list)
	rd.compute_list_end()

## Spawn up to `to_spawn` particles at the spout as ballistic jet particles.
## Returns the number actually spawned (respects pool capacity).
func spawn(to_spawn: int, p: Vector3, jit: float, pour: float, ph: float) -> int:
	var space := count - active_count
	var n := mini(to_spawn, maxi(space, 0))
	if n <= 0:
		return 0
	jet_spawn = p
	jitter = jit
	jet_pour_speed = pour
	phase = ph
	# The GPU fills the dead slots [prev_active_count, active_count) during the
	# next sim_step (run_mode 7). We only bump the counter here; the shader
	# initializes the new slots as jets at the spout.
	active_count += n
	return n

## Clear all particles (drain / new brew). Sets active_count to 0 and parks the
## GPU slots off-screen so the cup visibly empties (see _park_all).
func clear() -> void:
	active_count = 0
	prev_active_count = 0 # next spawn fills [0, n) again
	_park_all()

func configure_cup(cx: float, cz: float, r: float, bottom: float, rim: float) -> void:
	cup_cx = cx
	cup_cz = cz
	cup_r = r
	cup_bottom = bottom
	cup_rim = rim

## Top face of the base slab at `y`, as a rectangle centered on the cup's
## vertical axis with half-extents `hx`/`hz` in x/z. Spilled liquid lands here
## and piles instead of falling through the machine base.
func configure_base(y: float, hx: float, hz: float) -> void:
	floor_y = y
	floor_hx = hx
	floor_hz = hz

## Turn the base slab off (no floor collision): the scene falls back to the
## plain cup SDF, where spilled beads free-fall and are culled.
func disable_base() -> void:
	floor_y = FLOOR_DISABLED
	floor_hx = 0.0
	floor_hz = 0.0

func set_multimesh_aabb():
	var mm = %MultiMeshInstance3D
	if is_instance_valid(mm.multimesh):
		var aabb = AABB(mm.global_position, Vector3(length, height, width))
		mm.multimesh.custom_aabb = aabb

## Rest density rho0 for the poly6 kernel: the sum of W over a cubic lattice of
## particles spaced `rest_spacing` apart. SPH density is rho_i = sum_j W(r_ij)
## (mass = 1), which approximates the number density 1/spacing^3, so rho0 must
## be in those same units. The stock value (1.0) is ~5 orders of magnitude too
## small here, which leaves the pool permanently and violently over-pressured.
func _compute_rest_density() -> float:
	var h := smoothing_radius
	var d0 := rest_spacing if rest_spacing > 0.0 else radius * 2.0
	d0 = maxf(d0, 1e-5)
	var mult := 315.0 / (64.0 * PI * pow(h, 9.0))
	var span := int(ceil(h / d0))
	var rho := 0.0
	for i in range(-span, span + 1):
		for j in range(-span, span + 1):
			for k in range(-span, span + 1):
				var r := d0 * sqrt(float(i * i + j * j + k * k))
				if r < h:
					var v := h * h - r * r
					rho += mult * v * v * v
	return rho


func rebuild_buffers():
	if not has_node("%MultiMeshInstance3D"):
		return
	default_density = _compute_rest_density()

	var mm = MultiMesh.new()
	mm.use_colors = true
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.instance_count = count
	var aabb = AABB(%MultiMeshInstance3D.global_position, Vector3(length * 8, height * 8, width * 8))
	mm.custom_aabb = aabb
	# Park every slot off-screen so nothing shows before the first compute pass;
	# dead slots stay parked (clear() re-parks them via the GPU, see _park_all).
	for i in range(count):
		var t := Transform3D(Basis(), Vector3(0.0, -1000.0, 0.0))
		mm.set_instance_transform(i, t)

	# The drawn radius is deliberately smaller than the SPH radius. The settled
	# pool packs at a mean nearest-neighbour spacing of ~0.027 m (measured from
	# a dumped pool), while 2*radius = 0.036 m -- so ~98% of the drawn spheres
	# interpenetrated by up to ~4.7 mm on average and their coincident surfaces
	# z-fought every frame, which is the visible bead shimmer. Size the sphere
	# so neighbours stay apart at the observed rest spacing; the sim itself is
	# unchanged.
	var sphere := SphereMesh.new()
	var render_radius := radius * 0.7
	sphere.radius = render_radius
	sphere.height = 2.0 * render_radius
	sphere.radial_segments = 12
	sphere.rings = 6

	var mat := StandardMaterial3D.new()
	mat.vertex_color_use_as_albedo = true
	# No outline pass: it drew each bead's back-faces expanded by grow_amount.
	# At rest spacing (centres 2*radius apart) the grown shell of one bead
	# already intersects its neighbour's sphere, so those coincident surfaces
	# z-fight every frame (the pool flickers) and the black shell eats into the
	# neighbour (beads look like they shrink as they pack). It only became
	# visible once the density fix stopped the particles flying apart.
	sphere.material = mat
	mm.mesh = sphere

	%MultiMeshInstance3D.multimesh = mm
	# Draw every slot and never change this after rebuild. Dead slots sit
	# off-screen (parked by init above / _park_all on clear), so this is
	# visually identical to limiting the count -- but it never marks the CPU
	# instance cache dirty, so Godot never re-uploads it over the compute
	# shader's writes. See _park_all for the full explanation.
	mm.visible_instance_count = count

	var mm_rid = RenderingServer.multimesh_get_buffer_rd_rid(mm.get_rid())
	mm_rd_rid = mm_rid

	var shader_file: RDShaderFile = load("res://addons/SPH_3d_fluid_simulation/compute_shaders/compute_fluid.glsl")
	var shader_spirv: RDShaderSPIRV = shader_file.get_spirv()
	var shader = rd.shader_create_from_spirv(shader_spirv)
	pipeline = rd.compute_pipeline_create(shader)

	var pref_sum: RDShaderFile = load("res://addons/SPH_3d_fluid_simulation/compute_shaders/pref_sum.glsl")
	var shader_pref_spirv: RDShaderSPIRV = pref_sum.get_spirv()
	var sum_shader = rd.shader_create_from_spirv(shader_pref_spirv)
	sum_pipeline = rd.compute_pipeline_create(sum_shader)

	var pref_sum_hash_count_buffer = rd.storage_buffer_create(int_size * hash_oversizing * positions.size())
	var pref_sum_hash_count_buffer2 = rd.storage_buffer_create(int_size * hash_oversizing * positions.size())

	var unif1 := get_buffer_uniform(0, pref_sum_hash_count_buffer)
	var unif2 := get_buffer_uniform(1, pref_sum_hash_count_buffer2)
	first_step_sum_uniform_set = rd.uniform_set_create([unif1, unif2], sum_shader, 0)

	unif1.binding = 1
	unif2.binding = 0
	second_step_sum_uniform_set = rd.uniform_set_create([unif1, unif2], sum_shader, 0)

	var data = positions.to_byte_array()
	var positions_buffer = rd.storage_buffer_create(data.size(), data)
	positions_rid = positions_buffer
	var predicated_positions_buffer = rd.storage_buffer_create(data.size())
	var velocity_buffer = rd.storage_buffer_create(velocity.to_byte_array().size())
	velocity_rid = velocity_buffer
	var density_buffer = rd.storage_buffer_create(int_size * positions.size())
	density_rid = density_buffer
	var hash_count_buffer = rd.storage_buffer_create(int_size * hash_oversizing * positions.size())
	var hash_indexes_buffer = rd.storage_buffer_create(int_size * positions.size())
	var force_buffer = rd.storage_buffer_create(data.size())

	var positions_uniform = get_buffer_uniform(0, positions_buffer)
	var predicated_positions_uniform = get_buffer_uniform(1, predicated_positions_buffer)
	var velocity_uniform = get_buffer_uniform(2, velocity_buffer)
	var density_uniform = get_buffer_uniform(3, density_buffer)
	var hash_count_uniform = get_buffer_uniform(4, hash_count_buffer)
	var pref_sum_hash_count_uniform = get_buffer_uniform(5, pref_sum_hash_count_buffer)
	var hash_indexes_uniform = get_buffer_uniform(6, hash_indexes_buffer)
	var pref_sum_hash_count_uniform2 = get_buffer_uniform(7, pref_sum_hash_count_buffer2)
	var force_buffer_uniform = get_buffer_uniform(9, force_buffer)
	var mm_uniform = get_buffer_uniform(10, mm_rid)

	uniform_set = rd.uniform_set_create([
		positions_uniform,
		predicated_positions_uniform,
		velocity_uniform,
		density_uniform,
		hash_count_uniform,
		pref_sum_hash_count_uniform,
		hash_indexes_uniform,
		pref_sum_hash_count_uniform2,
		force_buffer_uniform,
		mm_uniform,
	], shader, 0)

func get_buffer_uniform(binding, buffer) -> RDUniform:
	var unif := RDUniform.new()
	unif.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	unif.binding = binding
	unif.add_id(buffer)
	return unif

@export_tool_button("Rebuild")
var rebuild := rebuild_buffers

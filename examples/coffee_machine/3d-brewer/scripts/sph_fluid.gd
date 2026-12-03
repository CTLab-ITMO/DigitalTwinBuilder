class_name SPHFluid
extends RefCounted
## CPU Smoothed-Particle-Hydrodynamics fluid for the coffee cup.
##
## Weakly-compressible SPH with a deliberately SOFT equation of state so it stays
## stable at a game-style fixed timestep (1/60 s) without the tiny CFL-limited
## substeps real WCSPH needs. Pressure is clamped to >= 0 and viscosity is XSPH
## velocity smoothing, so failure modes are bounded. Runs real-time at any
## renderer frame rate via a fixed-timestep accumulator.
##
## Single particle class: all particles spawn at the Spout at the
## flow-ml-derived rate, fall into the cup, splash and join the liquid pool.
## The visible particle radius is deliberately small relative to the rest
## spacing (r_render = 0.08*s, ~7x finer than a touching-bead surface) and the
## emission jitter is tiny, so the falling jet is thin. The pool renders as a
## fine granular droplet pile rather than a smooth surface.
##
## Collision geometry is derived from the cup's global AABB (runtime, so the
## cup can be moved/scaled in the editor).

# --- tunable constants ------------------------------------------------------

const MAX_PARTICLES := 4096 # render buffer / hard particle cap
const MIN_DENSITY := 1e-3 # clamp for empty-space density (avoids div-by-zero)
const EPS_DIST2 := 1e-10 # squared-distance epsilon for the neighbor search
const EPS_R := 1e-6 # radius epsilon for radial collision math

const DT_FIXED := 1.0 / 60.0 # physics timestep (fixed, independent of render fps)
const MAX_STEPS := 5 # max fixed timesteps consumed per render frame (time cap)
const LOW_QUALITY_MAX_STEPS := 3 # adaptive fallback: fewer steps (slight slow-mo)
const LOW_QUALITY_PARTICLES := 2000 # adaptive fallback: particle budget

const GRAVITY := Vector3(0.0, -50.0, 0.0) # stylized; real 9.8 would need tiny dt
const GAMMA := 7.0 # EOS exponent (steepness of the pressure response)
const SPEED_OF_SOUND := 1.4 # EOS stiffness; soft -> stable at dt=1/60
const MAX_VELOCITY := 1.3 # clamp runaway speeds (explosions/bounces)
const MAX_COMPRESSION := 2.5 # density cap inside the EOS (prevents rho^7 blowup)
const MIN_CUP_VOLUME := 1e-5 # guard against a degenerate cup AABB

const WALL_INSET := 0.85 # cup inner radius as fraction of AABB half-extent
const BASE_FRACTION := 0.10 # cup base thickness as fraction of AABB height
const KILL_PLANE_OFFSET := 1 # spill/overflow kill plane below the cup bottom
const SMOOTHING_RATIO := 1.2 # smoothing length h per rest spacing s
const SUPPORT_RATIO := 2.0 # kernel support radius per h

const XSPH_EPS := 0.4 # velocity smoothing strength (viscosity)
const RESTITUTION := 0.10 # wall bounce; low so splashes settle
const RENDER_RADIUS_RATIO := 0.2 # particle visual radius per s (~7x finer than touching)
const JITTER_RATIO := 0.001 # jet spawn spread per s (pencil-thin stream)

const JET_POUR_SPEED := 0.6 # downward jet speed at the spout (m/s)
const JET_LATERAL_SPEED := 0.001 # sideways fan half-range at the spout (m/s)
const JET_STAGGER_SPAN := 0.6 # fraction of the fall over which spawns are staggered

const DRAIN_SECONDS := 1.2 # cup-empty animation length after a brew
const MIN_FALL_DISTANCE := 0.001 # guard for a spout at/under the rim

const REST_DENSITY := 1.0 # rest density rho0 (particles of volume s^3, mass s^3)

const CELL_OFF := [-1, 0, 1] # neighbor cell offsets (constant -> no per-call allocations)

var positions := PackedVector3Array()
var velocities := PackedVector3Array()
var accel := PackedVector3Array()
var xsph_sum := PackedVector3Array()
var density := PackedFloat32Array()
var color_mix := PackedFloat32Array() # 0 = espresso brown, 1 = water amber
var stream_flag := PackedByteArray() # 1 = in-flight jet particle (ballistic)

var n := 0
var carry := 0.0

# cup geometry (global space)
var cup_cx := 0.0
var cup_cz := 0.0
var r_in := 0.1
var inner_bottom := 0.0
var rim_y := 1.0
var kill_y := -10.0
var spout := Vector3.ZERO

# SPH constants (from rest spacing s)
var s := 0.01
var h := 0.012
var support := 0.024
var cell_inv := 1.0 / 0.024
var m := 1.0
var rho0 := 1.0
var B := 0.0
var r_render := 0.005
var jitter := 0.004
var volume_per_particle_ml := 0.05
var cup_capacity_ml := 150.0

var particles_at_full := 3000
var max_steps := MAX_STEPS
var kernel_norm := 0.0

var time_acc := 0.0
var draining := false
var drain_timer := 0.0

var grid := {}


func setup(aabb: AABB, spout_pos: Vector3) -> void:
	var size := aabb.size
	cup_cx = aabb.position.x + size.x * 0.5
	cup_cz = aabb.position.z + size.z * 0.5
	r_in = minf(size.x, size.z) * 0.5 * WALL_INSET
	inner_bottom = aabb.position.y + size.y * BASE_FRACTION
	rim_y = aabb.position.y + size.y
	kill_y = aabb.position.y - KILL_PLANE_OFFSET
	spout = spout_pos

	var v_cup := maxf(PI * r_in * r_in * (rim_y - inner_bottom), MIN_CUP_VOLUME)
	s = pow(v_cup / float(particles_at_full), 1.0 / 3.0)
	h = SMOOTHING_RATIO * s
	support = SUPPORT_RATIO * h
	cell_inv = 1.0 / support
	kernel_norm = 1.0 / (PI * pow(h, 3.0))
	m = s * s * s
	rho0 = REST_DENSITY
	B = SPEED_OF_SOUND * SPEED_OF_SOUND * rho0 / GAMMA
	r_render = RENDER_RADIUS_RATIO * s # ~7x smaller than a touching-bead surface
	jitter = JITTER_RATIO * s # pencil-thin stream
	volume_per_particle_ml = cup_capacity_ml / float(particles_at_full)

	positions = PackedVector3Array()
	positions.resize(MAX_PARTICLES)
	velocities = PackedVector3Array()
	velocities.resize(MAX_PARTICLES)
	accel = PackedVector3Array()
	accel.resize(MAX_PARTICLES)
	xsph_sum = PackedVector3Array()
	xsph_sum.resize(MAX_PARTICLES)
	density = PackedFloat32Array()
	density.resize(MAX_PARTICLES)
	color_mix = PackedFloat32Array()
	color_mix.resize(MAX_PARTICLES)
	stream_flag = PackedByteArray()
	stream_flag.resize(MAX_PARTICLES)

	n = 0
	carry = 0.0
	time_acc = 0.0
	draining = false
	grid.clear()

	print("[sph] cup R=%.3f bottom=%.3f rim=%.3f | s=%.4f h=%.4f particles=%d ml/p=%.4f"
		% [r_in, inner_bottom, rim_y, s, h, particles_at_full, volume_per_particle_ml])


## Low quality for software rendering: fewer particles at setup and fewer
## fixed steps per frame (time runs slightly slow under load instead of
## exploding). The caller re-calls setup() afterwards to apply the new budget
## (safe while the cup is empty, i.e. during the heating phase).
func set_low_quality() -> void:
	max_steps = LOW_QUALITY_MAX_STEPS
	particles_at_full = LOW_QUALITY_PARTICLES


## Advance the fluid. Emission rate in ml/s (0 when not pouring), phase selects
## particle color. Draining and overflow kill rules are internal.
func update(delta: float, rate_ml_s: float, phase: String) -> void:
	if draining:
		drain_timer -= delta
		if drain_timer <= 0.0:
			n = 0
			draining = false

	if not draining and rate_ml_s > 0.0:
		_emit(rate_ml_s, phase, delta)

	time_acc += delta
	var steps := 0
	while time_acc >= DT_FIXED and steps < max_steps:
		time_acc -= DT_FIXED
		_build_grid()
		_compute_density()
		_apply_forces()
		_integrate(DT_FIXED)
		_collide_and_kill()
		steps += 1


func start_drain() -> void:
	if draining:
		return
	draining = true
	drain_timer = DRAIN_SECONDS


## A new brew interrupts a drain: clear the cup instantly and resume pouring.
func cancel_drain() -> void:
	n = 0
	draining = false
	carry = 0.0


func update_multimesh(mm: MultiMesh) -> void:
	mm.visible_instance_count = n
	if n == 0:
		return
	var basis := Basis().scaled(Vector3.ONE * (r_render * 2.0))
	for i in n:
		mm.set_instance_transform(i, Transform3D(basis, positions[i]))
		mm.set_instance_custom_data(i, Color(color_mix[i], 0.0, 0.0, 0.0))


# --- emission ---------------------------------------------------------------

func _emit(rate_ml_s: float, phase: String, delta: float) -> void:
	var cmix := 1.0 if phase == "water" else 0.0
	carry += rate_ml_s / volume_per_particle_ml * delta
	var count := int(carry)
	carry -= float(count)
	if count <= 0:
		return
	# Stagger spawns along the jet: at low render fps several particles are
	# emitted per frame; spawning them all at one point would let SPH pressure
	# (and later the cup pool) see an over-dense blob. Spawning them as a thin
	# vertical column keeps the jet looking continuous and thin.
	var fall := maxf(spout.y - rim_y, MIN_FALL_DISTANCE)
	for k in count:
		_spawn(cmix, spout.y - float(k) / float(count) * fall * JET_STAGGER_SPAN)


## Jet particles spawn at the Spout and are BALLISTIC (no SPH forces) until
## they enter the cup: a free-falling jet must not push itself apart sideways.
func _spawn(cmix: float, y: float) -> void:
	if n >= MAX_PARTICLES:
		return
	positions[n] = Vector3(spout.x + (randf() - 0.5) * jitter, y, spout.z + (randf() - 0.5) * jitter)
	velocities[n] = Vector3(
		(randf() - 0.5) * JET_LATERAL_SPEED, -JET_POUR_SPEED, (randf() - 0.5) * JET_LATERAL_SPEED)
	color_mix[n] = cmix
	stream_flag[n] = 1
	n += 1


# --- solver passes ----------------------------------------------------------

func _build_grid() -> void:
	grid.clear()
	for i in n:
		var p := positions[i]
		var key := _cell_key_xyz(
			int(floor(p.x * cell_inv)), int(floor(p.y * cell_inv)), int(floor(p.z * cell_inv)))
		if grid.has(key):
			grid[key].append(i)
		else:
			grid[key] = PackedInt32Array([i])


func _cell_key_xyz(ix: int, iy: int, iz: int) -> int:
	return (ix * 73856093) ^ (iy * 19349663) ^ (iz * 83492791)


func _compute_density() -> void:
	var support2 := support * support
	for i in n:
		if stream_flag[i] == 1:
			density[i] = MIN_DENSITY # jet particles have no SPH density
			continue
		var pi := positions[i]
		var rho := 0.0
		var ix := int(floor(pi.x * cell_inv))
		var iy := int(floor(pi.y * cell_inv))
		var iz := int(floor(pi.z * cell_inv))
		for dx in CELL_OFF:
			for dy in CELL_OFF:
				for dz in CELL_OFF:
					var key := _cell_key_xyz(ix + dx, iy + dy, iz + dz)
					if not grid.has(key):
						continue
					var cell: PackedInt32Array = grid[key]
					for j in cell:
						if j == i:
							continue
						if stream_flag[j] == 1:
							continue # jet particles contribute no mass
						var r := pi - positions[j]
						var d2 := r.length_squared()
						if d2 >= support2 or d2 < EPS_DIST2:
							continue
						rho += m * _kernel_w(sqrt(d2))
		density[i] = maxf(rho, MIN_DENSITY)


func _apply_forces() -> void:
	var support2 := support * support
	for i in n:
		accel[i] = GRAVITY
		xsph_sum[i] = Vector3.ZERO
	for i in n:
		if stream_flag[i] == 1:
			continue # jet particles: gravity only
		var pi := positions[i]
		var vi := velocities[i]
		var rho_i := density[i]
		var p_i := _pressure(rho_i)
		var ix := int(floor(pi.x * cell_inv))
		var iy := int(floor(pi.y * cell_inv))
		var iz := int(floor(pi.z * cell_inv))
		for dx in CELL_OFF:
			for dy in CELL_OFF:
				for dz in CELL_OFF:
					var key := _cell_key_xyz(ix + dx, iy + dy, iz + dz)
					if not grid.has(key):
						continue
					var cell: PackedInt32Array = grid[key]
					for j in cell:
						if j <= i:
							continue # each pair once
						if stream_flag[j] == 1:
							continue # no SPH force against jet particles
						var r := pi - positions[j]
						var d2 := r.length_squared()
						if d2 >= support2 or d2 < EPS_DIST2:
							continue
						var d := sqrt(d2)
						var grad_w := r * (_kernel_grad_scalar(d) / d) # dW/dr * rhat
						var rho_j := density[j]
						var p_j := _pressure(rho_j)
						var term := m * (p_i / (rho_i * rho_i) + p_j / (rho_j * rho_j))
						var f := grad_w * term
						accel[i] -= f
						accel[j] += f
						# XSPH velocity smoothing (accumulated, applied in _integrate)
						var w := _kernel_w(d)
						var dv := velocities[j] - vi
						xsph_sum[i] += dv * w
						xsph_sum[j] -= dv * w


func _pressure(rho: float) -> float:
	# cap the density inside the EOS: rho^7 explodes on hard compression, which
	# is the usual cause of SPH "explosions" at large timesteps.
	var rc := minf(rho / rho0, MAX_COMPRESSION)
	return maxf(0.0, B * (pow(rc, GAMMA) - 1.0))


func _integrate(dt: float) -> void:
	for i in n:
		var v := velocities[i] + accel[i] * dt + xsph_sum[i] * XSPH_EPS
		var spd := v.length()
		if spd > MAX_VELOCITY:
			v *= MAX_VELOCITY / spd
		velocities[i] = v
		positions[i] += v * dt


func _collide_and_kill() -> void:
	for i in range(n - 1, -1, -1):
		var p := positions[i]
		var v := velocities[i]
		if p.y < kill_y:
			_kill_swap(i)
			continue
		if stream_flag[i] == 1:
			# ballistic jet particle: no wall/bottom clamp. It joins the liquid
			# pool the moment it is inside the cup below the rim; a jet that
			# misses the cup keeps falling and is killed below it.
			if p.y < rim_y and _inside_cup(p):
				stream_flag[i] = 0
			continue
		if not draining:
			if p.y < inner_bottom + r_render:
				p.y = inner_bottom + r_render
				if v.y < 0.0:
					v.y = 0.0
		var dx := p.x - cup_cx
		var dz := p.z - cup_cz
		var r := sqrt(dx * dx + dz * dz)
		var limit := r_in - r_render
		if r > limit and p.y < rim_y:
			if r > EPS_R:
				var sc := limit / r
				p.x = cup_cx + dx * sc
				p.z = cup_cz + dz * sc
			var vr := (v.x * dx + v.z * dz) / maxf(r, EPS_R)
			if vr > 0.0:
				v.x -= vr * dx / maxf(r, EPS_R)
				v.z -= vr * dz / maxf(r, EPS_R)
				v.x *= RESTITUTION
				v.z *= RESTITUTION
		positions[i] = p
		velocities[i] = v


func _inside_cup(p: Vector3) -> bool:
	var dx := p.x - cup_cx
	var dz := p.z - cup_cz
	return dx * dx + dz * dz < r_in * r_in


func _kill_swap(i: int) -> void:
	var last := n - 1
	if i != last:
		positions[i] = positions[last]
		velocities[i] = velocities[last]
		color_mix[i] = color_mix[last]
		stream_flag[i] = stream_flag[last]
	n = last


# --- kernel (3D cubic spline, support 2h) -----------------------------------

func _kernel_w(d: float) -> float:
	var q := d / h
	if q <= 1.0:
		return kernel_norm * (1.0 - 1.5 * q * q + 0.75 * q * q * q)
	elif q < 2.0:
		var t := 2.0 - q
		return kernel_norm * 0.25 * t * t * t
	return 0.0


func _kernel_grad_scalar(d: float) -> float:
	var q := d / h
	if q <= 1.0:
		return kernel_norm * (-3.0 * q + 2.25 * q * q) / h
	elif q < 2.0:
		var t := 2.0 - q
		return kernel_norm * (-0.75 * t * t) / h
	return 0.0

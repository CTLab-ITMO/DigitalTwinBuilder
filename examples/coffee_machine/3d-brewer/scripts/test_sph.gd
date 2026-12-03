extends SceneTree
## Throwaway headless smoke test for the SPH solver: pours 2 ml/s into a small
## cup for 20 s and checks the fluid stays stable (bounded velocity, no NaN,
## particle count matches the ml mapping). Run: godot --headless --script res://scripts/test_sph.gd

func _init() -> void:
	var fluid = load("res://scripts/sph_fluid.gd").new()
	# 6 cm wide, 8 cm tall cup
	var aabb := AABB(Vector3(-0.03, 1.8, -0.03), Vector3(0.06, 0.08, 0.06))
	fluid.setup(aabb, Vector3(0.0, 2.0, 0.0))

	var dt := 1.0 / 60.0
	var t := 0.0
	var max_speed := 0.0
	var nan := false
	var peak_n := 0
	var out_of_cup := 0
	var t0 := Time.get_ticks_msec()
	var updates := 0
	while t < 20.0:
		fluid.update(dt, 2.0, "espresso")
		t += dt
		updates += 1
		peak_n = maxi(peak_n, fluid.n)
		for i in fluid.n:
			var v: Vector3 = fluid.velocities[i]
			var spd: float = v.length()
			if spd > max_speed:
				max_speed = spd
			var p: Vector3 = fluid.positions[i]
			if is_nan(p.x) or is_nan(p.y) or is_nan(p.z):
				nan = true
			# roughly inside cup radius or still in the falling stream above it
			var dx: float = p.x - fluid.cup_cx
			var dz: float = p.z - fluid.cup_cz
			if p.y < fluid.rim_y and dx * dx + dz * dz > (fluid.r_in + 0.05) * (fluid.r_in + 0.05):
				out_of_cup += 1

	var elapsed_ms := float(Time.get_ticks_msec() - t0)
	print("setup: R_in=%.4f bottom=%.4f rim=%.4f s=%.4f ml/p=%.4f" % [
		fluid.r_in, fluid.inner_bottom, fluid.rim_y, fluid.s, fluid.volume_per_particle_ml])
	print("final: n=%d peak=%d max_speed=%.2f nan=%s out_of_cup=%d" % [
		fluid.n, peak_n, max_speed, nan, out_of_cup])
	print("perf: %.1f ms/update (solver only, %d updates at ~%.0f particles)" % [
		elapsed_ms / float(updates), updates, peak_n])

	# 2 ml/s for 20 s = 40 ml at 0.05 ml/particle -> ~800 emitted; some still
	# in flight or drained? no drain here, so n should be ~800 (spill over 40%
	# fill never happens). Sanity range 600-900.
	if fluid.n < 600 or fluid.n > 900:
		print("FAIL: n out of range")
	if nan:
		print("FAIL: NaN positions")
	if max_speed > 3.5:
		print("FAIL: runaway speed %.2f" % max_speed)
	if out_of_cup > 0:
		print("FAIL: %d particles outside cup" % out_of_cup)

	# --- stream width at low fps (the scenario that used to blow the jet apart)
	fluid.setup(aabb, Vector3(0.0, 2.0, 0.0))
	t = 0.0
	var max_jet_rad := 0.0
	while t < 5.0:
		fluid.update(0.25, 2.0, "espresso") # 4 fps -> several spawns per frame
		t += 0.25
		for i in fluid.n:
			if fluid.stream_flag[i] == 1:
				var p: Vector3 = fluid.positions[i]
				var rad: float = sqrt(
					(p.x - fluid.spout.x) * (p.x - fluid.spout.x)
					+ (p.z - fluid.spout.z) * (p.z - fluid.spout.z))
				if rad > max_jet_rad:
					max_jet_rad = rad
	print("jet width: max radial offset from spout = %.3f m" % max_jet_rad)
	if max_jet_rad > 0.03:
		print("FAIL: jet too wide (%.3f m)" % max_jet_rad)
	print("TEST DONE")
	quit()

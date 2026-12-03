package simulator

import "math"

// Sensor model helpers. All functions are deterministic (no external rand), so
// the simulation is reproducible for tests.

// boilerSetpoint returns the target boiler temperature for the current state.
func boilerSetpoint(state State) float64 {
	switch state {
	case StateSteaming:
		return 130
	case StateError:
		return 22 // cooling down
	default:
		return 93
	}
}

// approachTo target with a first-order lag: T(t+dt) = target + (T-target)*exp(-dt/tau).
func approachTo(current, target, dt, tau float64) float64 {
	if tau <= 0 {
		return target
	}
	return target + (current-target)*math.Exp(-dt/tau)
}

// pumpPressure models the pump step response from pressure formula evaluated at
// elapsed seconds since pump-on: a ramp to 9 bar with a small overshoot (~9.3).
func pumpPressure(elapsed float64) float64 {
	ramp := 1 - math.Exp(-elapsed/0.5)
	overshoot := 1 + 0.12*math.Exp(-elapsed/2.0)
	return 9 * ramp * overshoot
}

// pressureDecay relaxes pressure back to zero after the pump is off.
func pressureDecay(p, dt float64) float64 {
	return p * math.Exp(-dt/0.4)
}

// flowRate derives ml/s from pressure and the nominal flow for the active phase.
func flowRate(pressure, nominal float64) float64 {
	f := nominal * clamp(pressure/9, 0, 1)
	// tiny deterministic wiggle so the gauge looks alive
	f += 0.02 * math.Sin(float64(int(pressure*100)))
	return math.Max(0, f)
}

func clamp(v, lo, hi float64) float64 {
	if v < lo {
		return lo
	}
	if v > hi {
		return hi
	}
	return v
}

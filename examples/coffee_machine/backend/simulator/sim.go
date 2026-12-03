package simulator

import (
	"sync"
	"time"
)

// Command is a user action sent to the simulator's tick goroutine via a channel.
type Command struct {
	Kind     string // "brew" | "stop" | "refill" | "anomaly"
	BrewType string // "espresso" | "americano" | "steam"
	VolumeMl float64
	TotalMl  float64
	// Anomaly names the fault to inject ("anomaly" kind): one of AnomalyKinds
	// (sensor-only) or PhysicalKinds ("overfill"), or "none" to clear.
	// DurationS holds a sensor fault for that many seconds (zero falls back to
	// defaultAnomalyHoldSec). An overfill is a real brew, so it ignores
	// DurationS and runs until its target volume is reached.
	Anomaly   string
	DurationS float64
}

// AnomalyKinds are the synthetic sensor faults the demo can inject, in
// display order. Each drives TWO correlated channels at once into a sustained
// MONOTONIC excursion well outside the channels' normal ranges (three rising
// ramps paired with a second rising ramp, and one falling ramp paired with a
// rising one).
//
// Two channels rather than one, because the detector's fused p-value is what
// gates an alert and a single faulted channel floors right at it. The M2AD
// `area` error subtracts rolling integrals of the signal, so a sustained
// constant — even one pinned far outside the normal band — cancels out and is
// reconstructed by the autoencoder (a flat 9 ml/s flow, verified against the
// live pipeline, scored p > 0.005 and was never flagged), and a symmetric
// oscillation nearly cancels its own rolling integral. A channel whose normal
// trace is already a ramp only sees a scale change from a bigger ramp, which
// the standardized error normalizes away. A monotonic excursion in a direction
// the channel never moves leaves a sustained signed area error, which is what
// the detector responds to — but a single such channel contributes only ~74 to
// the fused Fisher statistic, just short of the ~115 the gate needs, so one
// channel lands at the threshold. Two channels contribute ~148 and clear it
// with real margin. Each kind was confirmed to raise an alert end-to-end by
// injecting it into the running demo and watching `sensor_anomaly_results`.
var AnomalyKinds = []string{"boiler_overheat", "pressure_spike", "flow_spike", "dispensed_spike"}

// IsAnomalyKind reports whether kind names an injectable sensor fault.
func IsAnomalyKind(kind string) bool {
	for _, k := range AnomalyKinds {
		if k == kind {
			return true
		}
	}
	return false
}

// PhysicalKinds are faults with a visible effect on the 3D twin itself, unlike
// the sensor-only faults in AnomalyKinds.
//
// "overfill" is an ordinary americano with a larger target volume, poured at
// the normal flow rates: the cup fills past its brim and coffee runs over the
// lip in the rendered scene, and the brew finishes on its own like any other.
// The published telemetry is genuine model output (not an injected shape), so
// the detector sees the same excursion the camera does.
//
// "red_cup" is purely visual: the machine brews exactly as it normally would
// and the telemetry is untouched, but the renderer draws the cup red instead of
// white. It exists so the camera-side detector has an unmistakable scene change
// to score, one that leaves no sensor trace at all. It holds for the usual
// defaultAnomalyHoldSec and then clears itself.
var PhysicalKinds = []string{"overfill", "red_cup"}

// IsPhysicalKind reports whether kind names an injectable physical fault.
func IsPhysicalKind(kind string) bool {
	for _, k := range PhysicalKinds {
		if k == kind {
			return true
		}
	}
	return false
}

// IsInjectableKind reports whether kind may be sent to /anomaly: either a
// sensor-only fault or a physical one, or "none" to clear (handled by callers).
func IsInjectableKind(kind string) bool {
	return IsAnomalyKind(kind) || IsPhysicalKind(kind)
}

// defaultAnomalyHoldSec holds an injected fault long enough for a 30s detector
// pass to see a full window of anomalous readings before it clears itself.
const defaultAnomalyHoldSec = 90

// overfillTotalMl is the target an overfill pours: an ordinary americano with a
// much larger volume (the UI's normal maximum is 300 ml). At the stock 2.0/3.5
// ml/s flows the extra espresso + hot water is enough to fill the cup past its
// brim and spill over the lip, so the overflow is a real effect of the pour
// rather than a sped-up jet. The cup's rim holds ~370 ml, so 900 ml sends well
// over half the pour over the lip -- the earlier 450 ml spilled only ~80 ml,
// too little for the camera to read. Poured at normal flow it takes ~2.7 min,
// the same shape as a regular brew, and it ends when the state machine reaches
// this target -- there is no separate hold to expire.
const overfillTotalMl = 900.0

// SimConfig holds the tunable simulation parameters.
type SimConfig struct {
	HeatTauSec          float64
	EspressoMl          float64
	AmericanoEspressoMl float64
	AmericanoTotalMl    float64
	CupCapacityMl       float64
	TankCapacityMl      float64
	// StartReady skips the heating phase: the machine boots already hot and
	// accepts brew commands immediately (test/iteration convenience).
	StartReady bool
}

// Simulator runs the coffee-machine state machine. A single goroutine owns all
// mutation; commands arrive over a channel and are drained before each physics
// tick. The latest snapshot is readable concurrently via Last().
type Simulator struct {
	cfg SimConfig

	cmdCh chan Command
	done  chan struct{}
	once  sync.Once

	mu   sync.RWMutex
	last StateData

	// OnTick is invoked after each tick with the fresh snapshot (may be nil).
	OnTick func(StateData)

	// --- mutable state, tick goroutine only ---
	state          State
	boilerTemp     float64
	pressure       float64
	pumpOn         bool
	pumpElapsed    float64
	dispensed      float64
	targetMl       float64
	espressoTarget float64
	flowNominal    float64
	phase          string     // "espresso" | "water"
	recipe         BrewRecipe // active brew program (drives flow rates)
	steamOn        bool
	waterTank      float64
	errorMsg       string

	// --- injected sensor fault, tick goroutine only ---
	anomalyKind    string  // "" when none is active
	anomalyElapsed float64 // seconds the fault has been running
	anomalyDur     float64 // total hold, seconds
	anomalyStart   float64 // boiler temp when the fault began (ramp origin)
}

// New creates a Simulator. Zero fields in cfg fall back to sensible defaults.
func New(cfg SimConfig) *Simulator {
	if cfg.HeatTauSec <= 0 {
		cfg.HeatTauSec = 30
	}
	if cfg.EspressoMl <= 0 {
		cfg.EspressoMl = 30
	}
	if cfg.AmericanoEspressoMl <= 0 {
		cfg.AmericanoEspressoMl = 30
	}
	if cfg.AmericanoTotalMl <= 0 {
		cfg.AmericanoTotalMl = 200
	}
	if cfg.CupCapacityMl <= 0 {
		cfg.CupCapacityMl = 150
	}
	if cfg.TankCapacityMl <= 0 {
		cfg.TankCapacityMl = 1500
	}
	sim := &Simulator{
		cfg:        cfg,
		cmdCh:      make(chan Command, 8),
		done:       make(chan struct{}),
		state:      StateIdle,
		boilerTemp: 22, // room temperature
		waterTank:  1,  // full
	}
	if cfg.StartReady {
		sim.state = StateReady
		sim.boilerTemp = boilerSetpoint(StateReady)
	}
	return sim
}

// Start launches the tick goroutine. The machine powers on (IDLE -> HEATING).
func (s *Simulator) Start() {
	go s.run()
}

// Stop halts the tick goroutine.
func (s *Simulator) Stop() {
	s.once.Do(func() { close(s.done) })
}

// Last returns a copy of the latest snapshot.
func (s *Simulator) Last() StateData {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.last
}

// Send queues a command. Returns false if the queue is full (command dropped).
func (s *Simulator) Send(cmd Command) bool {
	select {
	case s.cmdCh <- cmd:
		return true
	default:
		return false
	}
}

// Tick advances the simulation by dt seconds, then publishes the fresh snapshot.
// Exported for tests; the run loop calls it on a fixed interval.
func (s *Simulator) Tick(dt float64) {
	if s.state == StateIdle {
		s.state = StateHeating // power-on
	}
	s.stepSensors(dt)
	s.checkFaults()
	s.stepStateMachine()
	s.stepAnomaly(dt)

	snap := s.snapshot()
	s.mu.Lock()
	s.last = snap
	s.mu.Unlock()
	if s.OnTick != nil {
		s.OnTick(snap)
	}
}

func (s *Simulator) run() {
	ticker := time.NewTicker(100 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-s.done:
			return
		case cmd := <-s.cmdCh:
			s.handle(cmd)
		case <-ticker.C:
			s.drainCommands()
			s.Tick(0.1)
		}
	}
}

func (s *Simulator) drainCommands() {
	for {
		select {
		case cmd := <-s.cmdCh:
			s.handle(cmd)
		default:
			return
		}
	}
}

// handle applies a user command. Brew only starts from READY; stop works from
// any active state and acts as a reset from ERROR.
func (s *Simulator) handle(cmd Command) {
	switch cmd.Kind {
	case "brew":
		if s.state != StateReady {
			return
		}
		switch cmd.BrewType {
		case "espresso":
			vol := cmd.VolumeMl
			if vol <= 0 {
				vol = s.cfg.EspressoMl
			}
			r := EspressoRecipe(vol)
			s.recipe = r
			s.state = StateBrewingEspresso
			s.beginDispense("espresso", r.TargetMl, r.EspressoMl, r.NominalFlow)
		case "americano":
			total := cmd.TotalMl
			if total <= 0 {
				total = s.cfg.AmericanoTotalMl
			}
			r := AmericanoRecipe(s.cfg.AmericanoEspressoMl, total)
			s.recipe = r
			s.state = StateBrewingAmericano
			s.beginDispense("espresso", r.TargetMl, r.EspressoMl, r.NominalFlow)
		case "steam":
			s.state = StateSteaming
			s.steamOn = true
		}
	case "refill":
		// Top the tank back to full. This only changes the water level: an
		// ERROR the empty tank caused is cleared by "stop", the same way any
		// other fault is, so the two commands stay independent.
		s.waterTank = 1
	case "anomaly":
		s.setAnomaly(cmd.Anomaly, cmd.DurationS)
	case "stop":
		switch s.state {
		case StateBrewingEspresso, StateBrewingAmericano:
			// finishBrew also clears an overfill, so stopping a pour by hand
			// does not leave the anomaly flag stuck on.
			s.finishBrew()
		case StateSteaming:
			s.steamOn = false
			s.state = StateReady
		case StateError:
			s.errorMsg = ""
			s.state = StateIdle // will transition to HEATING on next tick
		}
	}
}

func (s *Simulator) beginDispense(phase string, target, espressoTarget, nominal float64) {
	s.phase = phase
	s.targetMl = target
	s.espressoTarget = espressoTarget
	s.flowNominal = nominal
	s.dispensed = 0
	s.pumpOn = true
	s.pumpElapsed = 0
}

// stepSensors advances the physical models one dt.
func (s *Simulator) stepSensors(dt float64) {
	setpoint := boilerSetpoint(s.state)
	s.boilerTemp = approachTo(s.boilerTemp, setpoint, dt, s.cfg.HeatTauSec)

	if s.pumpOn {
		s.pumpElapsed += dt
		s.pressure = pumpPressure(s.pumpElapsed)
		flow := flowRate(s.pressure, s.flowNominal)
		s.dispensed += flow * dt
		s.waterTank -= flow * dt / s.cfg.TankCapacityMl
		s.waterTank = clamp(s.waterTank, 0, 1)
	} else {
		s.pressure = pressureDecay(s.pressure, dt)
	}
}

// checkFaults moves the machine to ERROR on empty tank (while pumping) or
// boiler overheat.
func (s *Simulator) checkFaults() {
	switch s.state {
	case StateBrewingEspresso, StateBrewingAmericano, StateSteaming, StateHeating:
		if s.pumpOn && s.waterTank < 0.05 {
			s.enterError("water tank empty")
		}
		if s.boilerTemp > 120 {
			s.enterError("boiler overheat")
		}
	}
}

func (s *Simulator) enterError(msg string) {
	s.state = StateError
	s.errorMsg = msg
	s.pumpOn = false
	s.steamOn = false
	s.phase = ""
	s.dispensed = 0
	// A real fault cuts an over-pour short along with everything else; clear
	// the flag so the snapshot stops advertising an anomaly that has ended.
	// Sensor faults are snapshot-only and are unaffected.
	if s.anomalyKind == "overfill" {
		s.clearAnomaly()
	}
}

// setAnomaly starts a fault, or clears the active one when kind is "none" (or
// unrecognised). A sensor fault is held for dur seconds; a non-positive dur
// falls back to defaultAnomalyHoldSec. "overfill" ignores dur: it starts a real
// brew program that ends on its own when its target is reached.
//
// Sensor faults (AnomalyKinds) shape only the published snapshot, not the
// physical model or the state machine, so the machine keeps running and the
// operator can toggle them without first clearing an ERROR. Physical faults
// (PhysicalKinds) are the opposite: they drive the model itself, so switching
// away from one must also unwind what it started.
func (s *Simulator) setAnomaly(kind string, dur float64) {
	wasOverfill := s.anomalyKind == "overfill"
	if !IsInjectableKind(kind) {
		s.clearAnomaly()
		if wasOverfill {
			s.finishBrew() // stop an over-pour left running by the cleared fault
		}
		return
	}
	if dur <= 0 {
		dur = defaultAnomalyHoldSec
	}
	s.anomalyKind = kind
	s.anomalyElapsed = 0
	s.anomalyDur = dur
	s.anomalyStart = s.boilerTemp // ramp origin for boiler_overheat
	if kind == "overfill" {
		s.beginOverfill()
	} else if wasOverfill {
		// switching straight from the over-pour to a sensor fault ends it
		s.finishBrew()
	}
}

func (s *Simulator) clearAnomaly() {
	s.anomalyKind = ""
	s.anomalyElapsed = 0
	s.anomalyDur = 0
}

// beginOverfill starts a real over-pour: an ordinary americano recipe with a
// larger target volume, using the stock flow rates. Nothing is sped up or made
// unreachable, so the state machine finishes it exactly like a regular brew;
// the extra volume is what makes the cup fill past the brim and spill.
func (s *Simulator) beginOverfill() {
	r := AmericanoRecipe(s.cfg.AmericanoEspressoMl, overfillTotalMl)
	s.recipe = r
	s.state = StateBrewingAmericano
	s.beginDispense("espresso", r.TargetMl, r.EspressoMl, r.NominalFlow)
}

// stepAnomaly ages the injected fault, clearing it when its hold expires. An
// overfill is different: it is a real brew program, not a shaped snapshot, so
// it has no hold -- it ends on its own when the state machine reaches its
// target, and finishBrew clears the anomaly then.
func (s *Simulator) stepAnomaly(dt float64) {
	if s.anomalyKind == "" {
		return
	}
	if s.anomalyKind == "overfill" {
		return
	}
	s.anomalyElapsed += dt
	if s.anomalyElapsed >= s.anomalyDur {
		s.clearAnomaly()
	}
}

// anomalyBoilerPeakC is the temperature boiler_overheat ramps toward: well
// above the ~93 °C brew setpoint and 130 °C steam setpoint, so the published
// reading runs away from anything the model has seen.
const anomalyBoilerPeakC = 200

// anomalyPressurePeakBar is where pressure_spike's ramp ends: far enough above
// the live band (max ~9.2 bar) that the climb is unmistakable at the 5 s Modbus
// poll, and steep enough for the area error to respond to the slope.
const anomalyPressurePeakBar = 50

// anomalyFlowPeakMlS, anomalyDispensedPeakMl and anomalyTargetPeakMl are the
// tops of the flow and volume-side sensor faults. Flow climbs there on a ramp;
// dispensed starts there and falls; target climbs there on a ramp. Each is
// several times the largest reading the channel produces normally (flow
// ~4.8 ml/s, dispensed ~260 ml, target ~260 ml), so the excursion leaves the
// trained range early.
//
// Every peak must also survive the Modbus wire format. The demo exposes each
// channel as a uint16 register scaled by 10/100/1000 (see the modbus package),
// but the detector decodes registers as signed int16 by default, so a ×10
// channel aliases once the physical value passes 3276.7. target_ml is the only
// ×10 channel driven this high, so its peak is capped below that: 3000 ml is
// still ~11x the largest normal target yet reads back unchanged.
const (
	anomalyFlowPeakMlS     = 50
	anomalyDispensedPeakMl = 999
	anomalyTargetPeakMl    = 3000
)

// applyAnomaly overwrites the faulted channels in a snapshot while an injected
// fault is live. Every shape is dynamic or far out of band, applied after the
// state machine so it never feeds back into it. Each kind writes two channels:
// a single channel's fused p-value floors at the alert gate, two clear it.
func (s *Simulator) applyAnomaly(d *StateData) {
	if s.anomalyKind == "" {
		return
	}
	d.Anomaly = s.anomalyKind
	progress := 0.0
	if s.anomalyDur > 0 {
		progress = clamp(s.anomalyElapsed/s.anomalyDur, 0, 1)
	}
	switch s.anomalyKind {
	case "boiler_overheat":
		// A runaway heater with a pump to match: the boiler reading ramps from
		// its real value to an impossible peak while pressure ramps with it.
		// The ramp, not the plateau, is what the area error responds to.
		d.BoilerTempC = round1(s.anomalyStart + progress*(anomalyBoilerPeakC-s.anomalyStart))
		d.PumpPressureBar = round1(progress * anomalyPressurePeakBar)
	case "pressure_spike":
		// A runaway pump drives pressure and flow up together. Normal brews
		// top out at ~9.2 bar and ~4.8 ml/s, so both climbs leave the band
		// immediately and keep rising, unlike an oscillation that only matches
		// the shape of an ordinary brew ramp.
		d.PumpPressureBar = round1(progress * anomalyPressurePeakBar)
		d.FlowRateMlS = round1(progress * anomalyFlowPeakMlS)
	case "flow_spike":
		// A stuck-high flow sensor paired with a runaway volume reading: flow
		// ramps to 50 ml/s (~10x the normal peak) while dispensed falls from an
		// impossible full value to 0. A flat flow plateau was tried and went
		// undetected — the plateau cancels inside the area window — and the
		// volume down-ramp is the opposite of dispensed_ml's normal upward
		// trace, so the pair carries a sustained signed area error on both
		// channels at once.
		d.FlowRateMlS = round1(progress * anomalyFlowPeakMlS)
		d.DispensedMl = round1(anomalyDispensedPeakMl * (1 - progress))
	case "dispensed_spike":
		// The volume reading runs away down while the recipe target runs away
		// up: the two volume-side channels move in opposite directions, far
		// outside everything the model has seen.
		d.DispensedMl = round1(anomalyDispensedPeakMl * (1 - progress))
		d.TargetMl = round1(progress * anomalyTargetPeakMl)
	}
}

// stepStateMachine advances brewing phases and completion transitions.
func (s *Simulator) stepStateMachine() {
	switch s.state {
	case StateHeating:
		if s.boilerTemp >= 92 {
			s.state = StateReady
		}
	case StateBrewingEspresso:
		if s.dispensed >= s.targetMl {
			s.finishBrew()
		}
	case StateBrewingAmericano:
		if s.phase == "espresso" && s.dispensed >= s.espressoTarget {
			s.phase = "water"
			s.flowNominal = s.recipe.WaterFlow
		} else if s.phase == "water" && s.dispensed >= s.targetMl {
			s.finishBrew()
		}
	}
}

func (s *Simulator) finishBrew() {
	s.pumpOn = false
	s.phase = ""
	s.dispensed = 0
	s.state = StateReady
	// An overfill is just a brew; once it completes (or is cut short) the
	// fault has ended with it, so clear the flag instead of leaving the
	// snapshot reporting an anomaly that is no longer happening.
	if s.anomalyKind == "overfill" {
		s.clearAnomaly()
	}
}

// snapshot builds the StateData pushed to consumers.
func (s *Simulator) snapshot() StateData {
	d := StateData{
		State:           s.state.String(),
		BoilerTempC:     round1(s.boilerTemp),
		PumpPressureBar: round1(s.pressure),
		WaterTank:       round3(s.waterTank),
		CoffeeLevel:     round3(clamp(s.dispensed/s.cfg.CupCapacityMl, 0, 1)),
		FlowRateMlS:     round1(0),
		DispensedMl:     round1(s.dispensed),
		TargetMl:        round1(s.targetMl),
		Phase:           s.phase,
		HeatingLED:      s.state == StateHeating,
		ReadyLED:        s.state == StateReady,
		PumpActive:      s.pumpOn,
		SteamLED:        s.state == StateSteaming,
		ErrorMsg:        s.errorMsg,
		Ts:              time.Now().UnixMilli(),
	}
	if s.pumpOn {
		d.FlowRateMlS = round1(flowRate(s.pressure, s.flowNominal))
	}
	s.applyAnomaly(&d)
	return d
}

func round1(v float64) float64 { return float64(int(v*10+0.5)) / 10 }
func round3(v float64) float64 { return float64(int(v*1000+0.5)) / 1000 }

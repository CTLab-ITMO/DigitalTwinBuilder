package simulator

import (
	"math"
	"testing"
)

// newTestSim builds a simulator with fast heating so tests don't take forever.
func newTestSim() *Simulator {
	return New(SimConfig{HeatTauSec: 2})
}

// heatToReady drives ticks until the machine reports READY (or gives up).
func heatToReady(t *testing.T, s *Simulator) {
	t.Helper()
	for i := 0; i < 2000; i++ {
		s.Tick(0.1)
		if s.Last().State == "READY" {
			return
		}
	}
	t.Fatal("machine never reached READY")
}

func TestHeatingReachesReady(t *testing.T) {
	s := newTestSim()
	heatToReady(t, s)
	snap := s.Last()
	if snap.State != "READY" {
		t.Fatalf("state = %s, want READY", snap.State)
	}
	if snap.BoilerTempC < 92 {
		t.Fatalf("boiler temp %v, want >= 92", snap.BoilerTempC)
	}
	if !snap.ReadyLED {
		t.Fatal("ready LED should be on in READY")
	}
}

func TestEspressoCompletesAtTarget(t *testing.T) {
	s := newTestSim()
	heatToReady(t, s)
	if !s.Send(Command{Kind: "brew", BrewType: "espresso", VolumeMl: 30}) {
		t.Fatal("command dropped")
	}
	s.drainCommands()

	var peakPressure float64
	completed := false
	ticks := 0
	sawEspressoPhase := false
	for i := 0; i < 2000; i++ {
		s.Tick(0.1)
		snap := s.Last()
		if snap.State == "BREWING_ESPRESSO" && snap.Phase == "espresso" {
			sawEspressoPhase = true
		}
		peakPressure = math.Max(peakPressure, snap.PumpPressureBar)
		if snap.State == "READY" && i > 0 {
			completed = true
			ticks = i
			break
		}
	}
	if !completed {
		t.Fatal("espresso never completed")
	}
	if !sawEspressoPhase {
		t.Fatal("espresso phase never reported")
	}
	if s.Last().Phase != "" {
		t.Fatalf("phase should be empty at READY, got %q", s.Last().Phase)
	}
	// 30 ml at ~2 ml/s with a pressure ramp should take ~15 s; a too-fast
	// flow (nominal mistaken for volume) finishes in ~2 s and fails here.
	if ticks < 50 { // 5 s minimum
		t.Fatalf("espresso finished in %d ticks (%.1f s), too fast", ticks, float64(ticks)*0.1)
	}
	if peakPressure > 12 {
		t.Fatalf("pressure overshoot too high: %v bar", peakPressure)
	}
	if peakPressure < 9 {
		t.Fatalf("pressure never reached 9 bar (peak %v)", peakPressure)
	}
}

func TestAmericanoTwoPhase(t *testing.T) {
	s := newTestSim()
	heatToReady(t, s)
	s.Send(Command{Kind: "brew", BrewType: "americano", TotalMl: 60})
	s.drainCommands()

	sawWaterPhase := false
	sawWaterPhaseReported := false
	completed := false
	var finalDispensed float64
	for i := 0; i < 4000; i++ {
		s.Tick(0.1)
		snap := s.Last()
		if snap.State == "BREWING_AMERICANO" && snap.FlowRateMlS > 3 {
			sawWaterPhase = true
			if snap.Phase == "water" {
				sawWaterPhaseReported = true
			}
		}
		if snap.State == "READY" && i > 0 {
			completed = true
			finalDispensed = snap.DispensedMl
			break
		}
	}
	if !completed {
		t.Fatal("americano never completed")
	}
	if !sawWaterPhase {
		t.Fatal("americano hot-water phase never engaged")
	}
	if !sawWaterPhaseReported {
		t.Fatal("americano water phase never reported via Phase field")
	}
	if finalDispensed != 0 {
		t.Fatalf("dispensed should reset to 0 on completion, got %v", finalDispensed)
	}
}

func TestTankEmptyTriggersError(t *testing.T) {
	s := newTestSim()
	heatToReady(t, s)
	s.waterTank = 0.02 // nearly empty (tick goroutine not running, safe to touch)
	s.Send(Command{Kind: "brew", BrewType: "espresso", VolumeMl: 300})
	s.drainCommands()
	for i := 0; i < 600; i++ {
		s.Tick(0.1)
		if s.Last().State == "ERROR" {
			return
		}
	}
	t.Fatal("expected ERROR from empty tank, never occurred")
}

func TestStopResets(t *testing.T) {
	s := newTestSim()
	heatToReady(t, s)
	s.Send(Command{Kind: "brew", BrewType: "espresso", VolumeMl: 30})
	s.drainCommands()
	s.Tick(0.1)
	s.Send(Command{Kind: "stop"})
	s.drainCommands()
	s.Tick(0.1)
	snap := s.Last()
	if snap.State != "READY" {
		t.Fatalf("state after stop = %s, want READY", snap.State)
	}
	if snap.PumpActive {
		t.Fatal("pump should be off after stop")
	}
}

func TestRefillTopsUpTheTank(t *testing.T) {
	s := newTestSim()
	heatToReady(t, s)
	s.waterTank = 0.3
	s.Send(Command{Kind: "refill"})
	s.drainCommands()
	s.Tick(0.1)
	if got := s.Last().WaterTank; got != 1 {
		t.Fatalf("water_tank after refill = %v, want 1", got)
	}
}

func TestRefillAndStopRecoverFromAnEmptyTank(t *testing.T) {
	s := newTestSim()
	heatToReady(t, s)
	s.waterTank = 0.02 // the empty-tank fault needs the pump to be running
	s.Send(Command{Kind: "brew", BrewType: "espresso", VolumeMl: 300})
	s.drainCommands()
	for i := 0; i < 600 && s.Last().State != "ERROR"; i++ {
		s.Tick(0.1)
	}
	if s.Last().State != "ERROR" {
		t.Fatal("expected ERROR from empty tank")
	}

	// Refill restores the water; stop is what clears the fault, as it does for
	// any other ERROR, and the machine heats back to READY.
	s.Send(Command{Kind: "refill"})
	s.Send(Command{Kind: "stop"})
	s.drainCommands()
	heatToReady(t, s)
	if got := s.Last().State; got != "READY" {
		t.Fatalf("state after refill+stop = %s, want READY", got)
	}
}

func TestInjectedAnomalyHitsTheRightChannels(t *testing.T) {
	cases := []struct {
		kind  string
		dur   float64
		check func(t *testing.T, s *Simulator)
	}{
		{"boiler_overheat", 30, func(t *testing.T, s *Simulator) {
			// The heater runs away and the pump follows: after 20 s each ramp
			// is two-thirds up, far above the ~93 °C brew band and ~9.2 bar.
			for i := 0; i < 200; i++ {
				s.Tick(0.1)
			}
			snap := s.Last()
			if snap.BoilerTempC <= 150 {
				t.Fatalf("boiler temp = %v, want a runaway ramp above 150", snap.BoilerTempC)
			}
			if snap.PumpPressureBar <= 25 {
				t.Fatalf("pressure = %v, want a climbing second ramp above 25", snap.PumpPressureBar)
			}
		}},
		{"flow_spike", 5, func(t *testing.T, s *Simulator) {
			// Flow ramps to 50 ml/s while dispensed falls from 999 ml to 0.
			// Check both ends of the volume down-ramp: it must start near 999
			// (an idle machine's 0 would fail here, so a missing companion
			// write cannot pass) and end near 0.
			for i := 0; i < 5; i++ { // ~0.6 s incl. the harness warm-up tick
				s.Tick(0.1)
			}
			if v := s.Last().DispensedMl; v < 850 {
				t.Fatalf("dispensed down-ramp did not start high (%v, want >= 850)", v)
			}
			peakFlow := 0.0
			for i := 0; i < 44; i++ { // to 4.9 s
				s.Tick(0.1)
				if f := s.Last().FlowRateMlS; f > peakFlow {
					peakFlow = f
				}
			}
			if peakFlow < 40 {
				t.Fatalf("flow ramp did not climb (peak %v, want >= 40)", peakFlow)
			}
			if v := s.Last().DispensedMl; v > 100 {
				t.Fatalf("dispensed companion did not fall (%v, want <= 100)", v)
			}
		}},
		{"dispensed_spike", 10, func(t *testing.T, s *Simulator) {
			// Dispensed runs away down from 999 ml while target runs away up:
			// the volume reading starts near the top and only falls, the
			// opposite of every normal trace, and the target climbs with it.
			for i := 0; i < 5; i++ { // 0.5 s
				s.Tick(0.1)
			}
			if v := s.Last().DispensedMl; v < 900 {
				t.Fatalf("dispensed down-ramp did not start high (%v, want >= 900)", v)
			}
			for i := 0; i < 90; i++ { // 9 s, near the end of the 10 s hold
				s.Tick(0.1)
			}
			snap := s.Last()
			if snap.DispensedMl > 100 {
				t.Fatalf("dispensed down-ramp did not fall (%v, want <= 100)", snap.DispensedMl)
			}
			if snap.TargetMl < 2000 {
				t.Fatalf("target companion did not climb (%v, want >= 2000)", snap.TargetMl)
			}
		}},
		{"pressure_spike", 60, func(t *testing.T, s *Simulator) {
			// Pressure ramps 0 -> 50 bar over the 60 s hold and flow ramps with
			// it: at 30 s each is halfway, well above the live maxima of
			// ~9.2 bar and ~4.8 ml/s.
			peakPressure, peakFlow := 0.0, 0.0
			for i := 0; i < 300; i++ { // 30 s
				s.Tick(0.1)
				snap := s.Last()
				if snap.PumpPressureBar > peakPressure {
					peakPressure = snap.PumpPressureBar
				}
				if snap.FlowRateMlS > peakFlow {
					peakFlow = snap.FlowRateMlS
				}
			}
			if peakPressure < 20 {
				t.Fatalf("pressure ramp did not climb (peak %v, want >= 20)", peakPressure)
			}
			if peakFlow < 20 {
				t.Fatalf("flow companion did not climb (peak %v, want >= 20)", peakFlow)
			}
		}},
	}
	for _, tc := range cases {
		t.Run(tc.kind, func(t *testing.T) {
			s := newTestSim()
			heatToReady(t, s)
			if !s.Send(Command{Kind: "anomaly", Anomaly: tc.kind, DurationS: tc.dur}) {
				t.Fatal("command dropped")
			}
			s.drainCommands()
			s.Tick(0.1)
			if got := s.Last().Anomaly; got != tc.kind {
				t.Fatalf("anomaly = %q, want %q", got, tc.kind)
			}
			tc.check(t, s)
		})
	}
}

func TestInjectedAnomalyLeavesTheMachineRunning(t *testing.T) {
	s := newTestSim()
	heatToReady(t, s)
	s.Send(Command{Kind: "anomaly", Anomaly: "boiler_overheat"})
	s.drainCommands()
	for i := 0; i < 50; i++ { // 5 s, well inside the 90 s default hold
		s.Tick(0.1)
	}
	snap := s.Last()
	if snap.State == "ERROR" {
		t.Fatal("an injected sensor fault must not trip the state machine")
	}
	if snap.BoilerTempC >= anomalyBoilerPeakC {
		t.Fatalf("boiler temp = %v, ramp should not have peaked yet", snap.BoilerTempC)
	}
	if snap.BoilerTempC <= 93 {
		t.Fatalf("boiler temp = %v, ramp should be climbing", snap.BoilerTempC)
	}
	if s.boilerTemp == snap.BoilerTempC {
		t.Fatal("injection must not overwrite the physical boiler model")
	}
}

func TestInjectedAnomalyExpiresOnItsOwn(t *testing.T) {
	s := newTestSim()
	heatToReady(t, s)
	s.Send(Command{Kind: "anomaly", Anomaly: "flow_spike", DurationS: 0.3})
	s.drainCommands()
	for i := 0; i < 5; i++ { // 0.5 s, past the 0.3 s hold
		s.Tick(0.1)
	}
	snap := s.Last()
	if snap.Anomaly != "" {
		t.Fatalf("anomaly still active after its hold: %q", snap.Anomaly)
	}
	if snap.FlowRateMlS == 9 {
		t.Fatal("flow rate still pinned at the fault value after the hold expired")
	}
}

func TestClearAnomalyStopsInjection(t *testing.T) {
	s := newTestSim()
	heatToReady(t, s)
	s.Send(Command{Kind: "anomaly", Anomaly: "flow_spike"})
	s.drainCommands()
	s.Tick(0.1)
	if s.Last().Anomaly != "flow_spike" {
		t.Fatal("injection did not start")
	}
	s.Send(Command{Kind: "anomaly", Anomaly: "none"})
	s.drainCommands()
	s.Tick(0.1)
	if s.Last().Anomaly != "" {
		t.Fatalf("clear left %q active", s.Last().Anomaly)
	}
}

func TestUnknownAnomalyKindIsNotInjected(t *testing.T) {
	s := newTestSim()
	heatToReady(t, s)
	s.Send(Command{Kind: "anomaly", Anomaly: "bogus"})
	s.drainCommands()
	s.Tick(0.1)
	if s.Last().Anomaly != "" {
		t.Fatalf("unknown kind injected: %q", s.Last().Anomaly)
	}
}

// TestOverfillIsAPhysicalFault: overfill is accepted as injectable but is not
// one of the sensor-only kinds, and it must not be treated as a telemetry-only
// fault (the machine has to actually over-pour).
func TestOverfillIsAPhysicalFault(t *testing.T) {
	if !IsInjectableKind("overfill") {
		t.Fatal("overfill should be injectable")
	}
	if IsAnomalyKind("overfill") {
		t.Fatal("overfill must not be a sensor-only fault")
	}
}

// TestRedCupIsAVisualFault: red_cup is injectable but not a sensor-only kind,
// and unlike every other fault it shapes no telemetry at all — it only shows up
// in the snapshot so the renderer can tint the cup. The machine must keep
// behaving exactly as normal (no brew started).
func TestRedCupIsAVisualFault(t *testing.T) {
	if !IsInjectableKind("red_cup") {
		t.Fatal("red_cup should be injectable")
	}
	if IsAnomalyKind("red_cup") {
		t.Fatal("red_cup must not be a sensor-only fault")
	}
	s := newTestSim()
	heatToReady(t, s)
	s.Send(Command{Kind: "anomaly", Anomaly: "red_cup"})
	s.drainCommands()
	s.Tick(0.1)
	snap := s.Last()
	if snap.Anomaly != "red_cup" {
		t.Fatalf("anomaly = %q, want red_cup", snap.Anomaly)
	}
	if snap.PumpActive || snap.State != "READY" {
		t.Fatalf("red_cup must not brew: state %s pump=%v", snap.State, snap.PumpActive)
	}
}

func TestOverfillAnomalyPoursPastTheCupCapacity(t *testing.T) {
	s := newTestSim()
	heatToReady(t, s)
	s.Send(Command{Kind: "anomaly", Anomaly: "overfill"})
	s.drainCommands()
	s.Tick(0.1)
	if got := s.Last().Anomaly; got != "overfill" {
		t.Fatalf("anomaly = %q, want overfill", got)
	}
	// An overfill is an ordinary americano with a bigger target. Pour until the
	// volume passes the cup capacity; the pour must still be running then, at
	// the stock water flow (not a sped-up jet).
	var snap StateData
	passed := false
	for i := 0; i < 3000; i++ { // up to 300 s
		s.Tick(0.1)
		snap = s.Last()
		if snap.DispensedMl > s.cfg.CupCapacityMl {
			passed = true
			break
		}
	}
	if !passed {
		t.Fatalf("overfill never dispensed past the %v ml cup capacity (last %v ml)",
			s.cfg.CupCapacityMl, snap.DispensedMl)
	}
	if snap.State != "BREWING_AMERICANO" {
		t.Fatalf("state = %s, want the over-pour still running", snap.State)
	}
	if !snap.PumpActive {
		t.Fatal("pump stopped: the over-pour ended before it reached its target")
	}
	if snap.FlowRateMlS > 4.0 {
		t.Fatalf("flow = %v ml/s, want the normal ~3.5 ml/s water flow", snap.FlowRateMlS)
	}
}

func TestOverfillCompletesLikeANormalBrew(t *testing.T) {
	s := newTestSim()
	heatToReady(t, s)
	s.Send(Command{Kind: "anomaly", Anomaly: "overfill"})
	s.drainCommands()

	// The over-pour is not held open by a timer: it finishes on its own when
	// the state machine reaches the bigger target, like any regular brew.
	completed := false
	for i := 0; i < 6000; i++ { // 900 ml at the stock flows takes ~2.7 min
		s.Tick(0.1)
		if snap := s.Last(); snap.State == "READY" && !snap.PumpActive {
			completed = true
			break
		}
	}
	if !completed {
		t.Fatalf("over-pour never finished (state %s)", s.Last().State)
	}
	if got := s.Last().Anomaly; got != "" {
		t.Fatalf("anomaly still active after the over-pour finished: %q", got)
	}
}

func TestClearingOverfillStopsThePour(t *testing.T) {
	s := newTestSim()
	heatToReady(t, s)
	s.Send(Command{Kind: "anomaly", Anomaly: "overfill"})
	s.drainCommands()
	s.Tick(0.1)
	s.Send(Command{Kind: "anomaly", Anomaly: "none"})
	s.drainCommands()
	s.Tick(0.1)
	snap := s.Last()
	if snap.Anomaly != "" {
		t.Fatalf("clear left %q active", snap.Anomaly)
	}
	if snap.PumpActive {
		t.Fatal("pump still running after the overfill was cleared")
	}
}

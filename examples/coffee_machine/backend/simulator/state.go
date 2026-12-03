package simulator

// State is the coffee-machine state machine state.
type State int

const (
	StateIdle State = iota
	StateHeating
	StateReady
	StateBrewingEspresso
	StateBrewingAmericano
	StateSteaming
	StateError
)

func (s State) String() string {
	switch s {
	case StateIdle:
		return "IDLE"
	case StateHeating:
		return "HEATING"
	case StateReady:
		return "READY"
	case StateBrewingEspresso:
		return "BREWING_ESPRESSO"
	case StateBrewingAmericano:
		return "BREWING_AMERICANO"
	case StateSteaming:
		return "STEAMING"
	case StateError:
		return "ERROR"
	}
	return "UNKNOWN"
}

// StateData is the full machine snapshot pushed to the UI and to Godot on every
// tick. JSON tags are the wire contract for both consumers.
type StateData struct {
	State           string  `json:"state"`
	BoilerTempC     float64 `json:"boiler_temp_c"`
	PumpPressureBar float64 `json:"pump_pressure_bar"`
	WaterTank       float64 `json:"water_tank"`   // 0..1 fraction
	CoffeeLevel     float64 `json:"coffee_level"` // 0..1 fraction of cup capacity
	FlowRateMlS     float64 `json:"flow_rate_ml_s"`
	DispensedMl     float64 `json:"dispensed_ml"`
	TargetMl        float64 `json:"target_ml"`
	Phase           string  `json:"phase"` // "espresso" | "water" | "" (not brewing)
	HeatingLED      bool    `json:"heating_led"`
	ReadyLED        bool    `json:"ready_led"`
	PumpActive      bool    `json:"pump_active"`
	SteamLED        bool    `json:"steam_led"`
	ErrorMsg        string  `json:"error_msg,omitempty"`
	// Anomaly names the synthetic sensor fault currently injected into the
	// telemetry, if any (see AnomalyKinds). Empty when the readings are real.
	Anomaly string `json:"anomaly,omitempty"`
	Ts      int64  `json:"ts"` // unix milliseconds
}

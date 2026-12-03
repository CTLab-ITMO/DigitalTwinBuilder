package simulator

// BrewRecipe describes a brew program: the target volume, the flow during the
// espresso phase, and whether a second hot-water phase follows (americano).
type BrewRecipe struct {
	Name        string
	TargetMl    float64 // total volume to dispense before completion
	EspressoMl  float64 // volume at which the espresso phase ends
	NominalFlow float64 // ml/s while pumping espresso
	WaterFlow   float64 // ml/s during the americano hot-water phase
}

// EspressoRecipe yields an espresso program for the given shot volume.
func EspressoRecipe(volumeMl float64) BrewRecipe {
	return BrewRecipe{Name: "espresso", TargetMl: volumeMl, EspressoMl: volumeMl, NominalFlow: 2.0}
}

// AmericanoRecipe yields a two-phase americano: an espresso shot, then hot water
// until the total target volume is reached.
func AmericanoRecipe(espressoMl, totalMl float64) BrewRecipe {
	return BrewRecipe{Name: "americano", TargetMl: totalMl, EspressoMl: espressoMl, NominalFlow: 2.0, WaterFlow: 3.5}
}

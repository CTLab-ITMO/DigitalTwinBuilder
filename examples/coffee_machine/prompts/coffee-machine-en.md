# Coffee-machine setup prompt (English)

Paste the text below as the first user message in the **Setup** chat. It is the
English counterpart of the Russian prompt used for the original recorded run.
`192.168.1.209` is the LAN address of the host that runs the simulator;
substitute your own address if the backend is started elsewhere. The Modbus
slave is read-only, so the address only has to be reachable from the container
that runs the anomaly detector.

The generated artifacts in [`../generated/`](../generated/) were produced from
the Russian factory description, so some asset names are still in Russian. The
schema and the numbers are the same.

---

I want to build a digital twin for our demonstration area. It is a coffee
machine (coffee brewer) that makes espresso and americano. I will tell you
everything I know up front so we do not have to go back and forth.

**PRODUCTION TYPE**

Demonstration beverage production: one automatic coffee machine that makes
espresso and americano to order. The area is a single workplace (station): the
coffee machine.

**PROCESSES**

1. heating water in the boiler (up to 93 °C);
2. brewing espresso (30 ml at 2.0 ml/s);
3. americano: 30 ml of espresso, then hot water at 3.5 ml/s up to 200 ml;
4. steam delivery;
5. clearing a fault and returning to READY.

**EQUIPMENT**

Coffee machine (coffee brewer): 1.4 kW boiler, vibration pump (rated 9 bar),
1500 ml water tank, brew group, camera over the working area.

**SENSORS (Modbus TCP, slave unit 1, read-only, IP 192.168.1.209, port 1502)**

- `boiler_temp_c` — boiler temperature, °C, register 0 (x10), setpoints:
  READY 93, STEAMING 130
- `pump_pressure_bar` — pump pressure, bar, register 1 (x100), nominal 9.0,
  peak 9.3 at start
- `water_tank` — water level in the tank, fraction of 1500 ml, register 2
  (x1000)
- `coffee_level` — level in the cup, fraction of 150 ml, register 3 (x1000)
- `flow_rate_ml_s` — flow rate, ml/s, register 4 (x10)
- `dispensed_ml` — dispensed volume, ml, register 5 (x10)
- `state_code` — state code, register 6: 0 IDLE, 1 HEATING, 2 READY,
  3 BREWING_ESPRESSO, 4 BREWING_AMERICANO, 5 STEAMING, 6 ERROR
- `target_ml` — requested volume, ml, register 7 (x10)

Discrete signals (coils 0..4): `heating_led`, `ready_led`, `pump_active`,
`steam_led`, `fault` (state == ERROR). All sensors are one Modbus slave at
192.168.1.209:1502.

**CAMERAS**

One camera: a render of the coffee machine's working area (Godot), published
through MediaMTX as stream `live/brewer`. RTSP: IP 192.168.1.209, port 8554.

**GOALS**

Online monitoring of the machine state; control of boiler temperature,
pressure and water level; early warning of faults (boiler overheat, empty
tank); accounting for water and energy per cup; visual control of the
dispensing area with the camera.

**DATA SOURCES AND UPDATE RATE**

Modbus TCP (register polling), the camera RTSP stream, and the machine HTTP /
WebSocket API (state and `/brew`, `/stop` commands). The simulator updates its
state every 100 ms, i.e. at 10 Hz.

**CRITICAL PARAMETERS AND THRESHOLDS**

- `boiler_temp_c`: above 120 °C — "boiler overheat" fault
- `water_tank`: below 0.05 (5 % of 1500 ml) while the pump is running — "empty
  tank" fault
- `pump_pressure_bar`: working range 0…9 bar

**LINE FOR THE SIMULATION MODEL**

A serial line with one station; orders arrive on average every 60 s.

- machine M1 (coffee machine): mean processing time 45 s (espresso ≈ 17 s,
  americano ≈ 64 s), availability 99.0 %, mean time to repair 300 s, working
  power 1.4 kW, idle power 0.35 kW
- buffer B0 before M1: capacity 4 orders
- defect rate 2 % (spill beside the cup or a stop caused by a fault)

Simulation horizon: 1800 s warm-up, 28800 s measurement window, 5
replications.

**ADDITIONAL DETAILS**

Tank 1500 ml, cup 150 ml, default espresso 30 ml, americano 30 ml of espresso
plus water up to 200 ml. Boiler thermal constant 30 s; the machine enters READY
at 92 °C. Units: time in seconds, power in kW, energy in kWh.

Please assemble the requirements from all of this data and return JSON.

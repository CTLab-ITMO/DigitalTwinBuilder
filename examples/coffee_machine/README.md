# Coffee-machine demo

A self-contained reference plant for DigitalTwinBuilder. One Go process
simulates a coffee machine, serves a small control UI, exposes the sensors over
**Modbus TCP**, and publishes a rendered camera feed over **RTSP/HLS**. The
machine accepts espresso and americano orders, can be driven continuously for
detector training, and can inject sensor faults and two visible faults
(**overfill** and **red cup**) on demand.

The demo is the reference for the live-twin pipeline: the simulator knows
nothing about the twin, the anomaly detector polls Modbus and RTSP, and the twin
reads the detector's rows from PostgreSQL.

```mermaid
flowchart LR
    UI[Browser :9080] -->|HTTP / WS| BE[Go backend :9080]
    BE --> SIM[Simulator<br/>100 ms tick]
    SIM --> MB[Modbus TCP<br/>:1502]
    SIM --> G[Godot renderer]
    G -->|JPEG over WS| BE
    BE -->|ffmpeg / RTMP| MTX[MediaMTX]
    MTX -->|RTSP :8554| DET[Anomaly detector]
    MTX -->|HLS :8888| UI
    MB --> DET
    DET --> DB[(PostgreSQL)]
    DB --> TWIN[Digital Twin / Twin tab]
```

## Layout

| Path | Contents |
|---|---|
| `backend/` | Go simulator, HTTP/WebSocket UI, Modbus TCP slave, RTSP/HLS pipeline |
| `backend/mediamtx.yml` | MediaMTX configuration (RTSP `:8554`, RTMP `:1935`, HLS `:8888`) |
| `3d-brewer/` | Godot 4.6 project that renders the machine and streams JPEG frames |
| `scripts/run.sh` | build and start the backend, Godot and the video pipeline |
| `scripts/brew-loop.sh` | drive continuous, varied brews for detector training |
| `scripts/fetch-mediamtx.sh` | download the MediaMTX binary into `backend/bin/` |
| `prompts/` | English setup prompt and follow-up corrections |
| `generated/` | Reference outputs produced by DigitalTwinBuilder for this plant |
| `factory-description-ru.txt` | Russian prose description used for the recorded extraction |

## Prerequisites

- Go 1.25+
- Linux (the scripts and the MediaMTX download are Linux-only)
- For the full demo: Godot 4.6 in `PATH` and `ffmpeg` built with `libopenh264`
- `curl` and `jq` for `brew-loop.sh`

The backend-only mode needs only Go.

## Start the simulator

```bash
cd examples/coffee_machine

# only once: fetch MediaMTX for the video pipeline
./scripts/fetch-mediamtx.sh

# full demo: simulator + 3D renderer + HLS/RTSP video
./scripts/run.sh

# no Godot, no video: simulator + UI + Modbus only
./scripts/run.sh --no-godot
```

The first mode starts the machine already heated (`-start-ready`), so it accepts
orders immediately. Open **http://localhost:9080**.

### Ports

| Port | Purpose |
|---:|---|
| 9080 | control UI, HTTP API and WebSocket (`/ws/state`, `/ws/godot`) |
| 1502 | Modbus TCP slave (unit 1, read-only) |
| 1935 | RTMP ingest for ffmpeg |
| 8554 | RTSP output: `rtsp://<host>:8554/live/brewer` |
| 8888 | HLS output: `http://<host>:8888/live/brewer/index.m3u8` |
| 8889 | WebRTC output |
| 9997 | MediaMTX API (loopback only) |

The services bind all interfaces, so another machine (or a container) can reach
them over the LAN. Use the host's LAN address in the setup prompt and in the
sensor rows; `192.168.1.209` is only the address of the machine where the
original run was recorded.

## Control UI

- **Espresso** and **Americano** brew with the volume selected by the sliders.
- **Stop** aborts the current brew and clears a fault.
- **Inject anomaly** starts one of:
  - `boiler_overheat`, `pressure_spike`, `flow_spike`, `dispensed_spike` —
    telemetry-only faults; the machine keeps working;
  - `overfill (spill)` — a real americano with a 900 ml target: the cup fills
    past the brim and coffee runs over the lip in the render;
  - `red_cup` — the machine brews normally, but the cup is drawn red; there is
    no sensor trace, so only the camera detector can see it.
- **Clear** removes an injected fault.

Sensor faults hold for 90 s by default (`duration_s` overrides it on the API).
An overfill is an ordinary brew and ends when it reaches its target.

### HTTP API

```bash
# current state
curl -sS http://localhost:9080/state | jq

# brew
curl -sS -X POST http://localhost:9080/brew \
  -H 'Content-Type: application/json' \
  -d '{"type":"espresso","volume_ml":30}'

curl -sS -X POST http://localhost:9080/brew \
  -H 'Content-Type: application/json' \
  -d '{"type":"americano","total_ml":200}'

# stop / refill
curl -sS -X POST http://localhost:9080/stop
curl -sS -X POST http://localhost:9080/refill

# inject and clear a fault
curl -sS -X POST http://localhost:9080/anomaly \
  -H 'Content-Type: application/json' \
  -d '{"kind":"overfill"}'

curl -sS -X POST http://localhost:9080/anomaly \
  -H 'Content-Type: application/json' \
  -d '{"kind":"none"}'
```

Valid `kind` values: `boiler_overheat`, `pressure_spike`, `flow_spike`,
`dispensed_spike`, `overfill`, `red_cup`, `none`.

## Modbus register map

The slave is read-only; write function codes are answered with an
illegal-function exception.

| Register | Signal | Scale | Unit |
|---:|---|---:|---|
| 0 | `boiler_temp_c` | 0.1 | °C |
| 1 | `pump_pressure_bar` | 0.01 | bar |
| 2 | `water_tank` | 0.001 | fraction of 1500 ml |
| 3 | `coffee_level` | 0.001 | fraction of 150 ml |
| 4 | `flow_rate_ml_s` | 0.1 | ml/s |
| 5 | `dispensed_ml` | 0.1 | ml |
| 6 | `state_code` | 1 | 0 IDLE, 1 HEATING, 2 READY, 3 BREWING_ESPRESSO, 4 BREWING_AMERICANO, 5 STEAMING, 6 ERROR |
| 7 | `target_ml` | 0.1 | ml |

Coils 0–4: `heating_led`, `ready_led`, `pump_active`, `steam_led`, `fault`.

## Run it through DigitalTwinBuilder

1. Start the main stack from the repository root:

   ```bash
   docker compose --profile full up -d --build
   ```

2. Open **http://localhost:8080**, go to **Setup**, and paste the prompt from
   [`prompts/coffee-machine-en.md`](prompts/coffee-machine-en.md). The assistant
   fills the requirements schema; every successful turn is saved immediately.

3. Open **Data** to inspect the extracted line, station, machine and 13
   sensors, or compare with [`generated/requirements.json`](generated/requirements.json).

4. Open **Digital Twin**:
   - **Prepare anomaly detection** builds the detector configuration from the
     current requirements;
   - **Start monitoring** makes this session active and starts Modbus/RTSP
     collection;
   - **Open Grafana** shows the sensor readings and detector results.

5. Optional: run `./scripts/brew-loop.sh` to generate a varied stream of normal
   brews for training, then inject a fault from the simulator UI and watch the
   alert appear.

### Detector thresholds

The detector reads its runtime knobs from PostgreSQL and re-reads them every
few seconds. The editor is served by the anomaly API:

```text
http://localhost:8001/admin/control
```

It exposes:

- **M2AD** (per zone): p-value threshold (default `0.005`), minimum training
  samples (`150`), retrain interval (`10`), auto-retrain, enable/disable, and a
  **Train** button;
- **CKAAD** (camera): score threshold (empty means the calibrated 95th
  percentile), minimum training samples (`200`), retrain interval (`50`);
- **Fusion**: cross-modal sensitivity `S` in `[0, 1]`, default `0`.

Changes apply within about 5 s; the detector restarts with the new
configuration and keeps its data.

## Generated artifacts

`generated/` contains real outputs from the coffee session recorded on the local
stack. Local session and version identifiers were removed so the files are
portable; the values and structure are unchanged.

| File | What it is |
|---|---|
| `requirements.json` | normalized requirements bundle (factory, line, station, machine, 13 sensors, camera, DES horizon) |
| `anomaly-config.json` | detector zone/source configuration built from those requirements |
| `des-run.json` | one baseline DES run: KPIs, replication summary, and the generated SimPy program |

The files are reference outputs, not runtime inputs. The running system always
builds its configuration from the current requirements version.

## Troubleshooting

| Symptom | Check |
|---|---|
| UI loads but video says "stream error" | Godot must be running and connected to `/ws/godot`; `ffmpeg` must support `libopenh264` |
| `mediamtx` not found | run `./scripts/fetch-mediamtx.sh` |
| Modbus connection refused | the simulator must be running; port `1502` must be reachable from the detector container |
| Detector writes no readings | sensor `ip`/`port` must point at the simulator host, and monitoring must be active in the Twin tab |
| `brew-loop.sh` cannot reach the backend | pass `--url http://<host>:9080` |

// Command backend runs the coffee-brewer demo: simulation state machine, web
// UI, Godot renderer bridge, and the Godot → ffmpeg → MediaMTX video pipeline.
package main

import (
	"context"
	"encoding/json"
	"log"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"syscall"
	"time"

	"coffe-brewer/backend/modbus"
	"coffe-brewer/backend/simulator"
	"coffe-brewer/backend/streaming"
	"coffe-brewer/backend/web"
	"coffe-brewer/backend/ws"
)

func main() {
	cfg := parseConfig()
	if err := cfg.validate(); err != nil {
		log.Fatalf("config: %v", err)
	}

	// --- Video pipeline: Godot JPEG frames -> ffmpeg -> RTMP -> MediaMTX -----
	// Skipped entirely in backend-only mode (-video=false), where there is no
	// Godot camera producing frames.
	var streamer *streaming.Streamer
	if cfg.Video {
		mtx := streaming.NewMediaMTX(cfg.MediaMTXBin, "mediamtx.yml")
		if err := mtx.Start(); err != nil {
			log.Fatalf("mediamtx: %v", err)
		}
		defer mtx.Stop()

		// Note: this Fedora ffmpeg build ships libopenh264, not libx264, so the
		// encoder is libopenh264 (H.264 baseline, low-complexity for low latency).
		ffArgs := []string{
			"-hide_banner", "-loglevel", "warning",
			"-f", "image2pipe", "-vcodec", "mjpeg", "-framerate", "15", "-i", "pipe:0",
			"-c:v", "libopenh264", "-b:v", "1500k", "-profile:v", "constrained_baseline",
			"-g", "30",
			"-pix_fmt", "yuv420p", "-r", "15",
			"-f", "flv", cfg.RTMPURL,
		}
		streamer = streaming.NewStreamer(cfg.FFmpegBin, ffArgs)
		streamer.Start()
		defer streamer.Stop()
	}

	// --- Simulation + subscriber hub -----------------------------------------
	sim := simulator.New(simulator.SimConfig{
		HeatTauSec:          cfg.HeatTauSec,
		EspressoMl:          cfg.EspressoMl,
		AmericanoEspressoMl: cfg.AmericanoEspressoMl,
		AmericanoTotalMl:    cfg.AmericanoTotalMl,
		CupCapacityMl:       cfg.CupCapacityMl,
		TankCapacityMl:      cfg.TankCapacityMl,
		StartReady:          cfg.StartReady,
	})
	hub := ws.NewHub()
	sim.OnTick = func(d simulator.StateData) {
		b, err := json.Marshal(d)
		if err != nil {
			return
		}
		hub.Broadcast(b)
	}
	sim.Start()
	defer sim.Stop()

	// --- Modbus TCP slave (external SCADA/PLC reads the simulated sensors) ---
	if cfg.ModbusAddr != "" {
		mb := modbus.New(cfg.ModbusAddr, sim.Last)
		if err := mb.Start(); err != nil {
			log.Fatalf("modbus: %v", err)
		}
		defer mb.Stop()
	}

	latest := func() []byte {
		b, err := json.Marshal(sim.Last())
		if err != nil {
			return nil
		}
		return b
	}

	// --- HTTP routes -----------------------------------------------------------
	mux := http.NewServeMux()
	mux.Handle("/", http.FileServer(http.FS(web.Assets)))
	mux.HandleFunc("/state", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Write(latest())
	})
	mux.HandleFunc("/brew", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "POST only", http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			Type     string  `json:"type"`
			VolumeMl float64 `json:"volume_ml"`
			TotalMl  float64 `json:"total_ml"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, "bad json", http.StatusBadRequest)
			return
		}
		switch req.Type {
		case "espresso", "americano", "steam":
		default:
			http.Error(w, "unknown brew type", http.StatusBadRequest)
			return
		}
		cmd := simulator.Command{Kind: "brew", BrewType: req.Type, VolumeMl: req.VolumeMl, TotalMl: req.TotalMl}
		if !sim.Send(cmd) {
			http.Error(w, "command queue full", http.StatusTooManyRequests)
			return
		}
		w.WriteHeader(http.StatusAccepted)
	})
	mux.HandleFunc("/stop", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "POST only", http.StatusMethodNotAllowed)
			return
		}
		sim.Send(simulator.Command{Kind: "stop"})
		w.WriteHeader(http.StatusAccepted)
	})
	mux.HandleFunc("/refill", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "POST only", http.StatusMethodNotAllowed)
			return
		}
		sim.Send(simulator.Command{Kind: "refill"})
		w.WriteHeader(http.StatusAccepted)
	})
	// /anomaly injects a fault for the detector demo. The body is
	// {"kind": "<one of simulator.AnomalyKinds|PhysicalKinds|none>",
	// "duration_s": N}. Sensor faults (AnomalyKinds) are telemetry-only: the
	// machine keeps running normally. Physical faults change the scene instead:
	// "overfill" makes the brewer over-pour so the cup spills, and "red_cup"
	// draws the cup red while the machine brews normally.
	mux.HandleFunc("/anomaly", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "POST only", http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			Kind      string  `json:"kind"`
			DurationS float64 `json:"duration_s"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, "bad json", http.StatusBadRequest)
			return
		}
		if req.Kind != "none" && !simulator.IsInjectableKind(req.Kind) {
			http.Error(w, "unknown anomaly kind", http.StatusBadRequest)
			return
		}
		cmd := simulator.Command{Kind: "anomaly", Anomaly: req.Kind, DurationS: req.DurationS}
		if !sim.Send(cmd) {
			http.Error(w, "command queue full", http.StatusTooManyRequests)
			return
		}
		w.WriteHeader(http.StatusAccepted)
	})
	mux.Handle("/ws/state", &ws.StateHandler{Hub: hub, Latest: latest})
	// A typed nil *Streamer would defeat the handler's `Frames != nil` check,
	// so pass a nil interface explicitly when the video pipeline is off.
	var frames ws.FrameSink
	if streamer != nil {
		frames = streamer
	}
	mux.Handle("/ws/godot", &ws.GodotHandler{
		Hub:            hub,
		Latest:         latest,
		Frames:         frames,
		OnConnected:    func() { log.Printf("godot connected") },
		OnDisconnected: func() { log.Printf("godot disconnected") },
	})

	// --- Godot renderer --------------------------------------------------------
	var godotCmd *exec.Cmd
	if cfg.SpawnGodot {
		var err error
		godotCmd, err = startGodot(cfg)
		if err != nil {
			log.Printf("godot: %v", err)
		} else {
			go func() {
				if err := godotCmd.Wait(); err != nil {
					log.Printf("godot exited: %v", err)
				}
			}()
		}
	}

	// --- Serve until signal -----------------------------------------------------
	server := &http.Server{Addr: cfg.HTTPAddr, Handler: mux}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	errCh := make(chan error, 1)
	go func() { errCh <- server.ListenAndServe() }()
	log.Printf("UI + API on http://%s", cfg.HTTPAddr)
	if cfg.Video {
		log.Printf("HLS stream: %s", cfg.HLSURL)
	} else {
		log.Printf("video pipeline disabled (no Godot camera)")
	}

	select {
	case err := <-errCh:
		log.Fatalf("http server: %v", err)
	case <-ctx.Done():
		log.Printf("shutting down…")
	}

	shutdownCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	server.Shutdown(shutdownCtx)

	if godotCmd != nil && godotCmd.Process != nil {
		godotCmd.Process.Kill()
		log.Printf("godot stopped (pid %d)", godotCmd.Process.Pid)
	}
}

// startGodot launches the Godot renderer windowed against the given project and
// returns immediately; the caller waits on the returned command and kills it on
// shutdown. It must NOT run headless: Godot 4.6 headless uses the dummy
// renderer, which produces blank captured frames.
func startGodot(cfg *Config) (*exec.Cmd, error) {
	cmd := exec.Command(cfg.GodotBin,
		"--path", cfg.GodotProject,
		"--resolution", "1280x720",
		"--windowed",
		"--",
		"--ws-url", cfg.GodotWSURL,
	)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	log.Printf("godot started (pid %d)", cmd.Process.Pid)
	return cmd, nil
}

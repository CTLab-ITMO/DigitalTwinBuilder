package main

import (
	"flag"
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

// Config holds all runtime settings. Every field is overridable via flags.
type Config struct {
	// Bind address for the Go HTTP/WebSocket server (UI + API). Binds all
	// interfaces so the UI is reachable remotely over the user's VPN; Godot
	// uses the loopback GodotWSURL and is unaffected.
	HTTPAddr string
	// Paths to external binaries.
	GodotBin     string
	GodotProject string
	MediaMTXBin  string
	FFmpegBin    string
	// Godot connection details.
	GodotWSURL string
	// Modbus TCP slave address for external SCADA/PLC clients; empty disables
	// the Modbus interface. Port 1502 is the conventional non-privileged
	// alternative to the standard 502 (which needs root).
	ModbusAddr string
	// Simulation knobs.
	HeatTauSec          float64
	EspressoMl          float64
	AmericanoEspressoMl float64
	AmericanoTotalMl    float64
	CupCapacityMl       float64
	TankCapacityMl      float64
	// MediaMTX RTMP publish endpoint (ffmpeg output).
	RTMPURL string
	// HLS playback URL handed to the UI.
	HLSURL string
	// Whether to spawn Godot automatically (off for scene-iteration dev mode).
	SpawnGodot bool
	// StartReady boots the simulator already heated (skip the ~2.5 min warm-up).
	StartReady bool
	// Video runs the ffmpeg -> MediaMTX pipeline for the Godot camera. Disable
	// together with SpawnGodot for backend-only testing without the camera.
	Video bool
}

func parseConfig() *Config {
	cfg := &Config{
		HTTPAddr:            ":9080",
		GodotBin:            "godot",
		GodotProject:        "../3d-brewer",
		MediaMTXBin:         "./bin/mediamtx",
		FFmpegBin:           "ffmpeg",
		GodotWSURL:          "ws://127.0.0.1:9080/ws/godot",
		ModbusAddr:          ":1502",
		HeatTauSec:          30.0,
		EspressoMl:          30.0,
		AmericanoEspressoMl: 30.0,
		AmericanoTotalMl:    200.0,
		CupCapacityMl:       150.0,
		TankCapacityMl:      1500.0,
		RTMPURL:             "rtmp://127.0.0.1:1935/live/brewer",
		HLSURL:              "http://127.0.0.1:8888/live/brewer/index.m3u8",
		SpawnGodot:          true,
		Video:               true,
	}
	flag.StringVar(&cfg.HTTPAddr, "http", cfg.HTTPAddr, "Go HTTP/WebSocket listen address")
	flag.StringVar(&cfg.GodotBin, "godot-bin", cfg.GodotBin, "path to godot binary")
	flag.StringVar(&cfg.GodotProject, "godot-project", cfg.GodotProject, "path to 3d-brewer Godot project dir")
	flag.StringVar(&cfg.MediaMTXBin, "mediamtx", cfg.MediaMTXBin, "path to mediamtx binary")
	flag.StringVar(&cfg.FFmpegBin, "ffmpeg", cfg.FFmpegBin, "path to ffmpeg binary")
	flag.StringVar(&cfg.GodotWSURL, "godot-ws-url", cfg.GodotWSURL, "WebSocket URL Godot should connect to")
	flag.StringVar(&cfg.ModbusAddr, "modbus-addr", cfg.ModbusAddr, "Modbus TCP slave address (empty disables)")
	flag.Float64Var(&cfg.EspressoMl, "espresso-ml", cfg.EspressoMl, "default espresso volume in ml")
	flag.Float64Var(&cfg.AmericanoTotalMl, "americano-ml", cfg.AmericanoTotalMl, "default americano total volume in ml")
	flag.Float64Var(&cfg.CupCapacityMl, "cup-ml", cfg.CupCapacityMl, "cup capacity in ml (coffee_level = dispensed/cup)")
	flag.Float64Var(&cfg.TankCapacityMl, "tank-ml", cfg.TankCapacityMl, "water tank capacity in ml")
	flag.BoolVar(&cfg.SpawnGodot, "spawn-godot", cfg.SpawnGodot, "spawn the Godot renderer as a child process")
	flag.BoolVar(&cfg.Video, "video", cfg.Video, "run the video pipeline (ffmpeg + MediaMTX) for the Godot camera")
	flag.BoolVar(&cfg.StartReady, "start-ready", cfg.StartReady, "boot the simulator already heated (skip warm-up)")
	flag.Parse()
	return cfg
}

// validate verifies that the binaries the selected modes actually use are
// reachable (bare names resolve via PATH). In backend-only mode (no Godot, no
// video) nothing is checked, so the demo runs on a machine without them.
func (c *Config) validate() error {
	if c.SpawnGodot {
		abs, err := filepath.Abs(c.GodotProject)
		if err != nil {
			return fmt.Errorf("godot project path: %w", err)
		}
		if fi, err := os.Stat(abs); err != nil || !fi.IsDir() {
			return fmt.Errorf("godot project directory %q not found", abs)
		}
		c.GodotProject = abs
		if err := resolveBinary("godot", c.GodotBin); err != nil {
			return err
		}
	}
	if c.Video {
		for name, p := range map[string]string{
			"ffmpeg":   c.FFmpegBin,
			"mediamtx": c.MediaMTXBin,
		} {
			if err := resolveBinary(name, p); err != nil {
				return err
			}
		}
	}
	return nil
}

// resolveBinary verifies a binary path exists; bare names (no slash) resolve via
// PATH and the resolved path is written back to the config.
func resolveBinary(name, path string) error {
	if !strings.ContainsRune(path, '/') {
		full, err := exec.LookPath(path)
		if err != nil {
			return fmt.Errorf("binary %q not found in PATH; use -%s-bin/-ffmpeg/-mediamtx flags", path, name)
		}
		log.Printf("%s: %s", name, full)
		return nil
	}
	full, err := filepath.Abs(path)
	if err != nil {
		return fmt.Errorf("%s path: %w", name, err)
	}
	if fi, err := os.Stat(full); err != nil || fi.IsDir() {
		return fmt.Errorf("%s binary %q not found", name, full)
	}
	log.Printf("%s: %s", name, full)
	return nil
}

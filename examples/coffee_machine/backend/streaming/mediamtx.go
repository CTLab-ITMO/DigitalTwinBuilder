package streaming

import (
	"fmt"
	"log"
	"net"
	"os/exec"
	"strings"
	"syscall"
	"time"
)

// MediaMTX manages the media-server subprocess (RTMP in, HLS/RTSP/WebRTC out).
type MediaMTX struct {
	bin    string
	config string
	cmd    *exec.Cmd
}

func NewMediaMTX(bin, config string) *MediaMTX {
	return &MediaMTX{bin: bin, config: config}
}

// Start launches MediaMTX and waits until its RTMP port accepts connections.
func (m *MediaMTX) Start() error {
	cmd := exec.Command(m.bin, m.config)
	cmd.Stdout = logWriter("mediamtx")
	cmd.Stderr = logWriter("mediamtx")
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("start mediamtx: %w", err)
	}
	m.cmd = cmd

	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		conn, err := net.DialTimeout("tcp", "127.0.0.1:1935", 250*time.Millisecond)
		if err == nil {
			conn.Close()
			log.Printf("mediamtx ready (rtmp :1935)")
			return nil
		}
		time.Sleep(250 * time.Millisecond)
	}
	return fmt.Errorf("mediamtx did not become ready on :1935 within 5s")
}

// Stop terminates MediaMTX gracefully (SIGTERM), then forcefully if needed.
func (m *MediaMTX) Stop() {
	if m.cmd == nil || m.cmd.Process == nil {
		return
	}
	m.cmd.Process.Signal(syscall.SIGTERM)
	done := make(chan struct{})
	go func() { m.cmd.Wait(); close(done) }()
	select {
	case <-done:
	case <-time.After(3 * time.Second):
		m.cmd.Process.Kill()
		<-done
	}
	log.Printf("mediamtx stopped")
}

// logWriter prefixes each line of a subprocess's output with a tag.
type logWriter string

func (l logWriter) Write(p []byte) (int, error) {
	for _, line := range strings.Split(strings.TrimRight(string(p), "\n"), "\n") {
		if line != "" {
			log.Printf("[%s] %s", l, line)
		}
	}
	return len(p), nil
}

package streaming

import (
	"bytes"
	"fmt"
	"io"
	"log"
	"os/exec"
	"sync"
	"sync/atomic"
	"time"
)

// frameStaleAfter is how long without a Godot frame before the stream is torn
// down (the renderer died or disconnected).
const frameStaleAfter = 5 * time.Second

// Streamer owns the video pipeline: it consumes JPEG frames from a FramePump,
// lazily spawns ffmpeg on the first frame, writes frames to ffmpeg's stdin
// (blocking writes backpressure into the pump, dropping stale frames), and
// restarts ffmpeg if it dies while frames are still flowing. A watchdog stops
// the stream when Godot stops sending frames.
type Streamer struct {
	bin  string
	args []string

	pump *FramePump

	mu        sync.Mutex
	stdin     io.WriteCloser // current ffmpeg stdin (nil when down)
	proc      *exec.Cmd      // current ffmpeg process
	lastFrame time.Time

	stopCh chan struct{}
	done   chan struct{}

	// fps instrumentation
	frames uint64
}

func NewStreamer(bin string, args []string) *Streamer {
	s := &Streamer{
		bin:    bin,
		args:   args,
		pump:   NewFramePump(),
		stopCh: make(chan struct{}),
		done:   make(chan struct{}),
	}
	return s
}

// Submit hands a JPEG frame to the pipeline (called from the WS read loop).
func (s *Streamer) Submit(frame []byte) {
	atomic.AddUint64(&s.frames, 1)
	s.mu.Lock()
	s.lastFrame = time.Now()
	s.mu.Unlock()
	s.pump.Submit(frame)
}

// SourceGone implements ws.FrameSink: the Godot connection dropped, so age the
// last-frame timestamp to trigger the watchdog's stream teardown.
func (s *Streamer) SourceGone() {
	s.mu.Lock()
	s.lastFrame = time.Time{}
	s.mu.Unlock()
}

// Start launches the writer and watchdog goroutines. Call once at startup.
func (s *Streamer) Start() {
	go s.writerLoop()
	go s.watchdogLoop()
	go s.fpsLogger()
}

// Stop gracefully shuts the pipeline down: the writer drains the pump, closes
// ffmpeg's stdin (EOF), and waits for the process to finish.
func (s *Streamer) Stop() {
	close(s.stopCh)
	s.pump.Close()
	<-s.done
	s.teardownFFmpeg(true)
}

func (s *Streamer) writerLoop() {
	defer close(s.done)
	for {
		frame := s.pump.Take()
		if frame == nil {
			return // Stop closed the pump
		}
		if err := s.ensureFFmpeg(); err != nil {
			log.Printf("stream: cannot start ffmpeg: %v", err)
			continue // try again on the next frame
		}
		if _, err := s.stdin.Write(frame); err != nil {
			log.Printf("stream: ffmpeg write failed: %v; tearing down", err)
			s.teardownFFmpeg(false)
		}
	}
}

// ensureFFmpeg spawns ffmpeg if it is not currently running.
func (s *Streamer) ensureFFmpeg() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.stdin != nil {
		return nil
	}
	cmd := exec.Command(s.bin, s.args...)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Start(); err != nil {
		return err
	}
	log.Printf("stream: ffmpeg started (pid %d)", cmd.Process.Pid)
	s.stdin = stdin
	s.proc = cmd
	go func() {
		if err := cmd.Wait(); err != nil {
			log.Printf("stream: ffmpeg exited: %v", err)
		}
		s.mu.Lock()
		s.stdin = nil
		s.proc = nil
		s.mu.Unlock()
		if stderr.Len() > 0 {
			log.Printf("stream: ffmpeg stderr tail: %s", tail(stderr.Bytes(), 512))
		}
	}()
	return nil
}

// teardownFFmpeg kills the current ffmpeg process, if any, and clears state.
// graceful=true closes stdin first so ffmpeg can finish the FLV before exit.
func (s *Streamer) teardownFFmpeg(graceful bool) {
	s.mu.Lock()
	stdin := s.stdin
	proc := s.proc
	s.stdin = nil
	s.proc = nil
	s.mu.Unlock()

	if stdin == nil {
		return
	}
	if graceful {
		stdin.Close() // EOF → ffmpeg finishes the stream
	}
	if proc != nil && proc.Process != nil {
		done := make(chan struct{})
		go func() { proc.Wait(); close(done) }()
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			proc.Process.Kill()
			<-done
		}
	}
}

// watchdogLoop stops the stream when Godot stops producing frames.
func (s *Streamer) watchdogLoop() {
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-s.stopCh:
			return
		case <-ticker.C:
			s.mu.Lock()
			stale := s.stdin != nil && time.Since(s.lastFrame) > frameStaleAfter
			s.mu.Unlock()
			if stale {
				log.Printf("stream: no frames from Godot for %v; stopping stream", frameStaleAfter)
				s.teardownFFmpeg(true)
			}
		}
	}
}

// fpsLogger reports the average frame rate every 10 s for verification.
func (s *Streamer) fpsLogger() {
	ticker := time.NewTicker(10 * time.Second)
	defer ticker.Stop()
	prev := atomic.LoadUint64(&s.frames)
	for {
		select {
		case <-s.stopCh:
			return
		case <-ticker.C:
			cur := atomic.LoadUint64(&s.frames)
			fps := float64(cur-prev) / 10
			prev = cur
			log.Printf("stream: ~%.1f fps from Godot", fps)
		}
	}
}

func tail(b []byte, n int) string {
	if len(b) > n {
		b = b[len(b)-n:]
	}
	return fmt.Sprintf("%q", b)
}

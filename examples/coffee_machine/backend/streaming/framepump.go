// Package streaming implements the Godot → ffmpeg → MediaMTX video path:
// a single-slot frame handoff with drop-on-backpressure, a lazily-started
// ffmpeg subprocess, a staleness watchdog, and the MediaMTX subprocess.
package streaming

import "sync"

// FramePump is a one-slot handoff between the Godot WebSocket read loop
// (producer) and the ffmpeg stdin writer (consumer). A new frame overwrites the
// slot, so if the consumer is slow the stale frame is dropped — latency is
// bounded to a single frame.
type FramePump struct {
	mu     sync.Mutex
	cond   *sync.Cond
	latest []byte
	closed bool
}

func NewFramePump() *FramePump {
	p := &FramePump{}
	p.cond = sync.NewCond(&p.mu)
	return p
}

// Submit stores the latest frame. frame must be an owned copy. Never blocks.
func (p *FramePump) Submit(frame []byte) {
	p.mu.Lock()
	p.latest = frame
	p.cond.Signal()
	p.mu.Unlock()
}

// Take waits for a frame, returns it, and clears the slot. After Close it
// returns nil (after draining any pending frame).
func (p *FramePump) Take() []byte {
	p.mu.Lock()
	defer p.mu.Unlock()
	for p.latest == nil && !p.closed {
		p.cond.Wait()
	}
	f := p.latest
	p.latest = nil
	return f
}

// Close wakes any blocked Take so the consumer can exit.
func (p *FramePump) Close() {
	p.mu.Lock()
	p.closed = true
	p.cond.Broadcast()
	p.mu.Unlock()
}

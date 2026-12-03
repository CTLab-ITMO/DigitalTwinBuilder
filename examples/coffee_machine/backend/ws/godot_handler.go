package ws

import (
	"log"
	"net/http"

	"github.com/gorilla/websocket"
)

// FrameSink receives JPEG frames submitted by the Godot renderer. Implemented
// by the streaming package.
type FrameSink interface {
	// Submit hands over one JPEG frame. The slice must be an owned copy; the
	// sink may retain it.
	Submit(frame []byte)
	// SourceGone notifies the sink that the Godot connection dropped.
	SourceGone()
}

// GodotHandler serves /ws/godot: it subscribes the renderer to the state
// broadcast (so Godot receives the same 10 Hz JSON as the UI) and forwards the
// binary JPEG frames Godot sends back to the streaming pipeline.
type GodotHandler struct {
	Hub    *Hub
	Latest func() []byte
	Frames FrameSink

	OnConnected    func()
	OnDisconnected func()
}

func (h *GodotHandler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	conn, err := upgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	client := h.Hub.Register(conn)
	defer h.Hub.Unregister(client)
	defer func() {
		if h.OnDisconnected != nil {
			h.OnDisconnected()
		}
	}()

	if h.Latest != nil {
		if b := h.Latest(); b != nil {
			h.Hub.Push(client, b)
		}
	}
	if h.OnConnected != nil {
		h.OnConnected()
	}

	for {
		mt, data, err := conn.ReadMessage()
		if err != nil {
			return
		}
		switch mt {
		case websocket.BinaryMessage:
			if h.Frames != nil {
				// gorilla may reuse the read buffer, so copy before handing off.
				h.Frames.Submit(append([]byte(nil), data...))
			}
		case websocket.TextMessage:
			log.Printf("godot: %s", data)
		}
	}
}

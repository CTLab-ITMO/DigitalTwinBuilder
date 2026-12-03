package ws

import (
	"net/http"

	"github.com/gorilla/websocket"
)

var upgrader = websocket.Upgrader{
	ReadBufferSize:  32 * 1024,
	WriteBufferSize: 32 * 1024,
	// Demo tool on a LAN; any origin is accepted.
	CheckOrigin: func(r *http.Request) bool { return true },
}

// StateHandler serves /ws/state to the UI: it subscribes the connection to the
// hub's 10 Hz state broadcast and immediately pushes the current snapshot.
type StateHandler struct {
	Hub    *Hub
	Latest func() []byte
}

func (h *StateHandler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	conn, err := upgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	client := h.Hub.Register(conn)
	defer h.Hub.Unregister(client)

	if h.Latest != nil {
		if b := h.Latest(); b != nil {
			h.Hub.Push(client, b)
		}
	}

	// UI sends nothing; keep reading so disconnect is detected.
	for {
		if _, _, err := conn.ReadMessage(); err != nil {
			return
		}
	}
}

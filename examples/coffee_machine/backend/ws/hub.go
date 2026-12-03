// Package ws provides the WebSocket layer: a subscriber hub for state pushes
// and the two upgrade handlers (/ws/state for the UI, /ws/godot for the Godot
// renderer).
package ws

import (
	"sync"

	"github.com/gorilla/websocket"
)

// Client is one subscribed WebSocket connection with a bounded send queue.
type Client struct {
	conn *websocket.Conn
	send chan []byte
}

// Hub tracks subscribed clients. Broadcast pushes the same message to every
// client, dropping slow ones instead of blocking the 10 Hz tick.
type Hub struct {
	mu      sync.Mutex
	clients map[*Client]struct{}
}

func NewHub() *Hub {
	return &Hub{clients: make(map[*Client]struct{})}
}

// Register adds the connection and starts its writer goroutine.
func (h *Hub) Register(conn *websocket.Conn) *Client {
	c := &Client{conn: conn, send: make(chan []byte, 16)}
	h.mu.Lock()
	h.clients[c] = struct{}{}
	h.mu.Unlock()
	go c.writePump()
	return c
}

// Unregister removes the client and stops its writer goroutine.
func (h *Hub) Unregister(c *Client) {
	h.mu.Lock()
	if _, ok := h.clients[c]; ok {
		delete(h.clients, c)
		close(c.send)
	}
	h.mu.Unlock()
}

// Broadcast delivers msg to all clients without blocking (slow clients drop
// the update). Callers must not mutate msg afterwards; marshal once per tick.
func (h *Hub) Broadcast(msg []byte) {
	h.mu.Lock()
	defer h.mu.Unlock()
	for c := range h.clients {
		select {
		case c.send <- msg:
		default:
		}
	}
}

// Push delivers msg to a single client, dropping it if the queue is full.
func (h *Hub) Push(c *Client, msg []byte) {
	select {
	case c.send <- msg:
	default:
	}
}

// writePump drains the send queue until it is closed or the write fails.
func (c *Client) writePump() {
	for msg := range c.send {
		if err := c.conn.WriteMessage(websocket.TextMessage, msg); err != nil {
			break
		}
	}
	c.conn.Close()
}

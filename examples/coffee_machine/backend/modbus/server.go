// Package modbus implements a minimal Modbus TCP slave that exposes the
// simulated coffee machine's sensors to external SCADA/PLC clients.
//
// The interface is read-only: input/holding registers (FC 3/4) carry the
// analog sensor values, coils/discrete inputs (FC 1/2) carry the status bits.
// Any write function code (5/6/15/16) is answered with an illegal-function
// exception, since the simulation only produces data — it does not consume
// setpoints over Modbus.
//
// Register map (unit 1, base 0):
//
//	Input registers (FC 4, also readable as FC 3):
//	  0  boiler_temp_c      x10    (93.4  -> 934)
//	  1  pump_pressure_bar  x100   (9.30  -> 930)
//	  2  water_tank         x1000  (0.750 -> 750, fraction of capacity)
//	  3  coffee_level       x1000  (0.200 -> 200, fraction of cup capacity)
//	  4  flow_rate_ml_s     x10    (2.3   -> 23)
//	  5  dispensed_ml       x10    (15.0  -> 150)
//	  6  state_code         1:1    (0 IDLE,1 HEATING,2 READY,3 BREWING_ESPRESSO,
//	                               4 BREWING_AMERICANO,5 STEAMING,6 ERROR)
//	  7  target_ml          x10    (30.0  -> 300)
//
//	Coils / discrete inputs (FC 1 / FC 2, base 0):
//	  0  heating_led
//	  1  ready_led
//	  2  pump_active
//	  3  steam_led
//	  4  fault  (state == ERROR)
package modbus

import (
	"encoding/binary"
	"errors"
	"io"
	"log"
	"net"
	"sync"
	"time"

	"coffe-brewer/backend/simulator"
)

const (
	maxRegs  = 8 // number of input registers
	maxBits  = 5 // number of coils/discrete inputs
	unitID   = 1
	protocol = 0 // Modbus TCP protocol identifier
)

// Registers/coils are filled from the latest simulator snapshot, so the slave
// is a pull model: values are read on demand when a client polls.
const (
	regBoilerTemp  = 0
	regPressure    = 1
	regWaterTank   = 2
	regCoffeeLevel = 3
	regFlowRate    = 4
	regDispensed   = 5
	regState       = 6
	regTarget      = 7
)

const (
	bitHeating = 0
	bitReady   = 1
	bitPump    = 2
	bitSteam   = 3
	bitFault   = 4
)

// modbus exception codes
const (
	excIllegalFunction  = 1
	excIllegalDataAddr  = 2
	excIllegalDataValue = 3
)

// Server is a Modbus TCP slave bound to one address. It serves the simulator
// snapshot supplied by last() to any number of concurrent clients.
type Server struct {
	addr   string
	last   func() simulator.StateData
	ln     net.Listener
	conns  map[net.Conn]struct{}
	mu     sync.Mutex
	wg     sync.WaitGroup
	closed bool
}

// New creates a slave that answers from last(). Start begins listening.
func New(addr string, last func() simulator.StateData) *Server {
	return &Server{
		addr:  addr,
		last:  last,
		conns: make(map[net.Conn]struct{}),
	}
}

// Addr returns the bound address (useful when started on port 0).
func (s *Server) Addr() string {
	if s.ln == nil {
		return s.addr
	}
	return s.ln.Addr().String()
}

// Start binds the listener and launches the accept loop. Returns the first
// bind error, if any.
func (s *Server) Start() error {
	ln, err := net.Listen("tcp", s.addr)
	if err != nil {
		return err
	}
	s.ln = ln
	log.Printf("modbus: TCP slave on %s (unit %d, read-only)", s.Addr(), unitID)
	s.wg.Add(1)
	go s.acceptLoop()
	return nil
}

// Stop closes the listener and all active connections and waits for the
// accept loop to exit.
func (s *Server) Stop() {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.closed = true
	for c := range s.conns {
		c.Close()
	}
	s.mu.Unlock()
	if s.ln != nil {
		s.ln.Close()
	}
	s.wg.Wait()
}

func (s *Server) acceptLoop() {
	defer s.wg.Done()
	for {
		conn, err := s.ln.Accept()
		if err != nil {
			return // listener closed
		}
		s.mu.Lock()
		if s.closed {
			s.mu.Unlock()
			conn.Close()
			return
		}
		s.conns[conn] = struct{}{}
		s.mu.Unlock()
		s.wg.Add(1)
		go func() {
			defer s.wg.Done()
			s.serveConn(conn)
		}()
	}
}

func (s *Server) serveConn(conn net.Conn) {
	defer func() {
		conn.Close()
		s.mu.Lock()
		delete(s.conns, conn)
		s.mu.Unlock()
	}()
	for {
		// Idle clients that never close get reaped by the read deadline.
		conn.SetReadDeadline(time.Now().Add(30 * time.Second))
		resp, err := readRequest(conn, s.last)
		if err != nil {
			return
		}
		conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
		if _, err := conn.Write(resp); err != nil {
			return
		}
	}
}

// mbapHeader is the 7-byte Modbus TCP application header preceding each PDU.
func mbapHeader(tid uint16, pduLen int) []byte {
	h := make([]byte, 7)
	binary.BigEndian.PutUint16(h[0:2], tid)
	binary.BigEndian.PutUint16(h[2:4], protocol)
	binary.BigEndian.PutUint16(h[4:6], uint16(pduLen+1)) // unit id + PDU
	h[6] = unitID
	return h
}

// readRequest reads one MBAP-framed request, produces the full response frame,
// and returns it. Any I/O error returns nil + err (connection is dropped).
func readRequest(r io.Reader, last func() simulator.StateData) ([]byte, error) {
	var hdr [7]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return nil, err
	}
	length := int(binary.BigEndian.Uint16(hdr[4:6]))
	if length < 2 || length > 254 { // unit + PDU, PDU max 253
		return nil, errors.New("modbus: malformed MBAP length")
	}
	pdu := make([]byte, length-1)
	if _, err := io.ReadFull(r, pdu); err != nil {
		return nil, err
	}
	unit := hdr[6]
	if unit != unitID {
		// Unknown slave: drop the connection rather than answer, matching
		// typical single-slave gateways.
		return nil, errors.New("modbus: unknown unit id")
	}
	respPDU := handlePDU(last(), pdu)
	frame := mbapHeader(binary.BigEndian.Uint16(hdr[0:2]), len(respPDU))
	return append(frame, respPDU...), nil
}

// handlePDU turns one request PDU into the response PDU. Pure, so tests can
// drive it without a socket.
func handlePDU(sd simulator.StateData, pdu []byte) []byte {
	if len(pdu) < 1 {
		return exception(1, excIllegalDataValue)
	}
	fc := pdu[0]
	switch fc {
	case 1, 2:
		return readBits(fc, sd, pdu)
	case 3, 4:
		return readRegs(fc, sd, pdu)
	case 5, 6, 15, 16:
		// Writes are not supported: the slave only exposes sensor data.
		return exception(fc, excIllegalFunction)
	default:
		return exception(fc, excIllegalFunction)
	}
}

// exception builds a Modbus exception response PDU.
func exception(fc byte, code byte) []byte {
	return []byte{fc | 0x80, code}
}

// readRegs handles FC 3/4: start addr + quantity, big-endian 16-bit registers.
func readRegs(fc byte, sd simulator.StateData, pdu []byte) []byte {
	if len(pdu) != 5 {
		return exception(fc, excIllegalDataValue)
	}
	addr := int(binary.BigEndian.Uint16(pdu[1:3]))
	qty := int(binary.BigEndian.Uint16(pdu[3:5]))
	if qty == 0 || addr+qty > maxRegs {
		return exception(fc, excIllegalDataAddr)
	}
	regs := registerTable(sd)
	resp := make([]byte, 2+qty*2)
	resp[0] = fc
	resp[1] = byte(qty * 2)
	for i := 0; i < qty; i++ {
		binary.BigEndian.PutUint16(resp[2+i*2:], regs[addr+i])
	}
	return resp
}

// readBits handles FC 1/2: coils packed LSB-first into bytes.
func readBits(fc byte, sd simulator.StateData, pdu []byte) []byte {
	if len(pdu) != 5 {
		return exception(fc, excIllegalDataValue)
	}
	addr := int(binary.BigEndian.Uint16(pdu[1:3]))
	qty := int(binary.BigEndian.Uint16(pdu[3:5]))
	if qty == 0 || addr+qty > maxBits {
		return exception(fc, excIllegalDataAddr)
	}
	bits := bitTable(sd)
	nbytes := (qty + 7) / 8
	resp := make([]byte, 2+nbytes)
	resp[0] = fc
	resp[1] = byte(nbytes)
	for i := 0; i < qty; i++ {
		if bits[addr+i] {
			resp[2+i/8] |= 1 << uint(i%8)
		}
	}
	return resp
}

// registerTable snapshots the analog sensors. Values are scaled and clamped so
// a misbehaving simulation can never overflow a 16-bit register.
func registerTable(sd simulator.StateData) []uint16 {
	return []uint16{
		scale(sd.BoilerTempC, 10),
		scale(sd.PumpPressureBar, 100),
		scale(sd.WaterTank, 1000),
		scale(sd.CoffeeLevel, 1000),
		scale(sd.FlowRateMlS, 10),
		scale(sd.DispensedMl, 10),
		stateCode(sd.State),
		scale(sd.TargetMl, 10),
	}
}

func scale(v float64, mult float64) uint16 {
	scaled := v * mult
	if scaled < 0 {
		return 0
	}
	if scaled > 65535 {
		return 65535
	}
	return uint16(scaled + 0.5)
}

// stateCode maps the state string to the register's enum value.
func stateCode(state string) uint16 {
	switch state {
	case "IDLE":
		return 0
	case "HEATING":
		return 1
	case "READY":
		return 2
	case "BREWING_ESPRESSO":
		return 3
	case "BREWING_AMERICANO":
		return 4
	case "STEAMING":
		return 5
	case "ERROR":
		return 6
	}
	return 0xFFFF
}

func bitTable(sd simulator.StateData) []bool {
	return []bool{
		sd.HeatingLED,
		sd.ReadyLED,
		sd.PumpActive,
		sd.SteamLED,
		sd.State == "ERROR",
	}
}

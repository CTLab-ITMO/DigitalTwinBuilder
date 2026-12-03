package modbus

import (
	"encoding/binary"
	"io"
	"net"
	"testing"
	"time"

	"coffe-brewer/backend/simulator"
)

// sample builds a realistic READY snapshot the tests assert against.
func sample() simulator.StateData {
	return simulator.StateData{
		State:           "READY",
		BoilerTempC:     93.4,
		PumpPressureBar: 0.0,
		WaterTank:       0.750,
		CoffeeLevel:     0.200,
		FlowRateMlS:     0.0,
		DispensedMl:     15.0,
		TargetMl:        30.0,
		HeatingLED:      false,
		ReadyLED:        true,
		PumpActive:      false,
		SteamLED:        false,
		ErrorMsg:        "",
		Ts:              0,
	}
}

// readReq builds a request PDU: fc, addr, quantity (big-endian).
func readReq(fc byte, addr, qty uint16) []byte {
	pdu := make([]byte, 5)
	pdu[0] = fc
	binary.BigEndian.PutUint16(pdu[1:3], addr)
	binary.BigEndian.PutUint16(pdu[3:5], qty)
	return pdu
}

func TestReadInputRegisters(t *testing.T) {
	resp := handlePDU(sample(), readReq(4, 0, 8))
	if resp[0] != 4 {
		t.Fatalf("fc = %d, want 4", resp[0])
	}
	if int(resp[1]) != 16 {
		t.Fatalf("byte count = %d, want 16", resp[1])
	}
	want := []uint16{934, 0, 750, 200, 0, 150, 2, 300}
	for i, w := range want {
		got := binary.BigEndian.Uint16(resp[2+i*2:])
		if got != w {
			t.Errorf("reg %d = %d, want %d", i, got, w)
		}
	}
}

func TestReadPartialRegisters(t *testing.T) {
	// Read only state + target (addr 6, qty 2).
	resp := handlePDU(sample(), readReq(3, 6, 2))
	if resp[0] != 3 {
		t.Fatalf("fc = %d, want 3", resp[0])
	}
	if got := binary.BigEndian.Uint16(resp[2:4]); got != 2 {
		t.Errorf("state = %d, want 2 (READY)", got)
	}
	if got := binary.BigEndian.Uint16(resp[4:6]); got != 300 {
		t.Errorf("target = %d, want 300", got)
	}
}

func TestReadCoils(t *testing.T) {
	resp := handlePDU(sample(), readReq(1, 0, 5))
	if resp[0] != 1 {
		t.Fatalf("fc = %d, want 1", resp[0])
	}
	if resp[1] != 1 {
		t.Fatalf("byte count = %d, want 1", resp[1])
	}
	// Only ready_led (bit 1) is set -> 0b00000010.
	if resp[2] != 0x02 {
		t.Errorf("coil bits = %#x, want 0x02", resp[2])
	}
}

func TestDiscreteInputsAlias(t *testing.T) {
	resp := handlePDU(sample(), readReq(2, 1, 1))
	if resp[0] != 2 || resp[2] != 1 {
		t.Fatalf("discrete input 1 = %#x, want 1 (ready_led)", resp[2])
	}
}

func TestFaultBitInError(t *testing.T) {
	sd := sample()
	sd.State = "ERROR"
	resp := handlePDU(sd, readReq(1, 4, 1))
	if resp[2] != 1 {
		t.Errorf("fault bit = %#x, want 1", resp[2])
	}
}

func TestOutOfRangeAddress(t *testing.T) {
	resp := handlePDU(sample(), readReq(4, 7, 2)) // addr 7 + qty 2 > 8
	if resp[0] != 4|0x80 || resp[1] != excIllegalDataAddr {
		t.Fatalf("want exception 2, got %#v", resp)
	}
	resp = handlePDU(sample(), readReq(1, 5, 1)) // only 5 bits (0..4)
	if resp[0] != 1|0x80 || resp[1] != excIllegalDataAddr {
		t.Fatalf("want exception 2, got %#v", resp)
	}
}

func TestZeroQuantity(t *testing.T) {
	resp := handlePDU(sample(), readReq(3, 0, 0))
	if resp[0] != 3|0x80 || resp[1] != excIllegalDataAddr {
		t.Fatalf("want exception 2, got %#v", resp)
	}
}

func TestWriteRejected(t *testing.T) {
	for _, fc := range []byte{5, 6, 15, 16} {
		resp := handlePDU(sample(), []byte{fc, 0, 0, 0, 1})
		if resp[0] != fc|0x80 || resp[1] != excIllegalFunction {
			t.Errorf("fc %d: want exception 1, got %#v", fc, resp)
		}
	}
}

func TestUnknownFunction(t *testing.T) {
	resp := handlePDU(sample(), []byte{0x2B, 0, 0, 0, 0})
	if resp[0] != 0x2B|0x80 || resp[1] != excIllegalFunction {
		t.Fatalf("want exception 1, got %#v", resp)
	}
}

// TestEndToEnd opens the real TCP listener and drives one full request over a
// socket, verifying the MBAP framing on the wire.
func TestEndToEnd(t *testing.T) {
	srv := New("127.0.0.1:0", sample)
	if err := srv.Start(); err != nil {
		t.Fatalf("start: %v", err)
	}
	defer srv.Stop()

	conn, err := net.DialTimeout("tcp", srv.Addr(), 2*time.Second)
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	defer conn.Close()

	// Request: read 8 input registers from addr 0 (unit 1).
	req := append(mbapHeader(0x1234, 5), readReq(4, 0, 8)...)
	if _, err := conn.Write(req); err != nil {
		t.Fatalf("write: %v", err)
	}
	conn.SetReadDeadline(time.Now().Add(2 * time.Second))
	resp := make([]byte, 2+1+1+16) // mbap(7) + fc(1) + nbytes(1) + 16
	if _, err := io.ReadFull(conn, resp); err != nil {
		t.Fatalf("read: %v", err)
	}
	if got := binary.BigEndian.Uint16(resp[0:2]); got != 0x1234 {
		t.Errorf("tid = %#x, want 0x1234", got)
	}
	if resp[6] != 1 {
		t.Errorf("unit = %d, want 1", resp[6])
	}
	if resp[7] != 4 || resp[8] != 16 {
		t.Fatalf("pdu = %#v, want fc=4 nbytes=16", resp[7:9])
	}
	if got := binary.BigEndian.Uint16(resp[9:11]); got != 934 {
		t.Errorf("boiler reg = %d, want 934", got)
	}
}

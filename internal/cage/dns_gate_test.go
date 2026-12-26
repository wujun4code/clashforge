package cage

import (
	"context"
	"encoding/binary"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"github.com/wujun4code/clashforge/internal/config"
)

// buildMockAResponse constructs a minimal RFC 1035 A-record wire response for a query.
func buildMockAResponse(req []byte, ip net.IP) []byte {
	_, _, _, qEnd, err := parseDNSQuestion(req)
	if err != nil {
		return nil
	}
	resp := make([]byte, qEnd+16)
	resp[0], resp[1] = req[0], req[1]
	binary.BigEndian.PutUint16(resp[2:4], 0x8180) // QR=1, RD=1, RA=1, NOERROR
	binary.BigEndian.PutUint16(resp[4:6], 1)      // QDCOUNT=1
	binary.BigEndian.PutUint16(resp[6:8], 1)      // ANCOUNT=1
	copy(resp[12:qEnd], req[12:qEnd])
	// Answer: pointer to offset 12 (0xC00C), TYPE=A(1), CLASS=IN(1), TTL=60, RDLEN=4, IPv4
	ans := resp[qEnd:]
	binary.BigEndian.PutUint16(ans[0:2], 0xC00C)
	binary.BigEndian.PutUint16(ans[2:4], dnsTypeA)
	binary.BigEndian.PutUint16(ans[4:6], dnsClassIN)
	binary.BigEndian.PutUint32(ans[6:10], 60)
	binary.BigEndian.PutUint16(ans[10:12], 4)
	copy(ans[12:16], ip.To4())
	return resp
}

func TestDNSGate_UDPTCP_AAAABlock_DoHTunnel_AndFailClosed(t *testing.T) {
	var primaryCalls atomic.Int32
	var fallbackCalls atomic.Int32
	var failPrimary atomic.Bool

	primaryDoH := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		primaryCalls.Add(1)
		if r.Header.Get("Content-Type") != "application/dns-message" {
			http.Error(w, "bad content-type", http.StatusUnsupportedMediaType)
			return
		}
		if failPrimary.Load() {
			http.Error(w, "primary down", http.StatusBadGateway)
			return
		}
		q, _ := io.ReadAll(r.Body)
		resp := buildMockAResponse(q, net.IPv4(104, 16, 132, 229))
		w.Header().Set("Content-Type", "application/dns-message")
		_, _ = w.Write(resp)
	}))
	defer primaryDoH.Close()

	fallbackDoH := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fallbackCalls.Add(1)
		q, _ := io.ReadAll(r.Body)
		resp := buildMockAResponse(q, net.IPv4(1, 2, 3, 4))
		w.Header().Set("Content-Type", "application/dns-message")
		_, _ = w.Write(resp)
	}))
	defer fallbackDoH.Close()

	var gateOpen atomic.Bool
	gateOpen.Store(true)

	var seenDevicePort atomic.Int32
	gate := NewDNSGate(DNSGateConfig{
		ListenAddr:      "127.0.0.1:0",
		Upstreams:       []string{primaryDoH.URL, fallbackDoH.URL},
		EnforceGateOpen: true,
		IsGateOpen:      func(string) bool { return gateOpen.Load() },
		TransportFactory: func(d config.CageDevice) http.RoundTripper {
			seenDevicePort.Store(int32(d.ListenerPort))
			return http.DefaultTransport
		},
	})

	gate.UpdateDevices([]config.CageDevice{{
		ID:           "cage_local",
		Name:         "test-vm",
		IP:           "127.0.0.1",
		LockedProxy:  "US-Node-1",
		ListenerPort: 18100,
		Enabled:      true,
	}})

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if err := gate.Start(ctx); err != nil {
		t.Fatalf("start dns gate: %v", err)
	}
	defer func() { _ = gate.Stop() }()

	// Helper for UDP query
	udpQuery := func(q []byte) []byte {
		conn, err := net.DialTimeout("udp4", gate.BoundUDPAddr(), 2*time.Second)
		if err != nil {
			t.Fatalf("dial udp: %v", err)
		}
		defer conn.Close()
		_ = conn.SetDeadline(time.Now().Add(3 * time.Second))
		if _, err := conn.Write(q); err != nil {
			t.Fatalf("write udp: %v", err)
		}
		buf := make([]byte, 4096)
		n, err := conn.Read(buf)
		if err != nil {
			t.Fatalf("read udp: %v", err)
		}
		return buf[:n]
	}

	// 1. AAAA query MUST be suppressed with empty NOERROR without hitting DoH
	aaaaReq := BuildDNSQuery(0x1111, "api.anthropic.com", dnsTypeAAAA)
	aaaaResp := udpQuery(aaaaReq)
	if binary.BigEndian.Uint16(aaaaResp[0:2]) != 0x1111 {
		t.Fatalf("AAAA response txid mismatch")
	}
	rcode, ips, err := ParseARecords(aaaaResp)
	if err != nil || rcode != dnsRcodeNoError || len(ips) != 0 {
		t.Fatalf("expected empty NOERROR for AAAA, got rcode=%d ips=%v err=%v", rcode, ips, err)
	}
	if primaryCalls.Load() != 0 {
		t.Fatalf("AAAA query must not hit DoH upstream, got %d calls", primaryCalls.Load())
	}

	// 2. A query (even for .cn domain!) MUST go through DoH via device's isolated listener
	cnReq := BuildDNSQuery(0x2222, "baidu.cn", dnsTypeA)
	cnResp := udpQuery(cnReq)
	if binary.BigEndian.Uint16(cnResp[0:2]) != 0x2222 {
		t.Fatalf("A response txid mismatch")
	}
	rcode, ips, err = ParseARecords(cnResp)
	if err != nil || rcode != dnsRcodeNoError || len(ips) != 1 || ips[0].String() != "104.16.132.229" {
		t.Fatalf("expected 104.16.132.229 via DoH, got rcode=%d ips=%v err=%v", rcode, ips, err)
	}
	if seenDevicePort.Load() != 18100 {
		t.Fatalf("expected device listener port 18100, got %d", seenDevicePort.Load())
	}

	// 3. TCP query + failover to secondary DoH when primary fails
	failPrimary.Store(true)
	tcpReq := BuildDNSQuery(0x3333, "cloudflare.com", dnsTypeA)
	tcpConn, err := net.DialTimeout("tcp4", gate.BoundTCPAddr(), 2*time.Second)
	if err != nil {
		t.Fatalf("dial tcp: %v", err)
	}
	defer tcpConn.Close()
	_ = tcpConn.SetDeadline(time.Now().Add(3 * time.Second))
	var lenBuf [2]byte
	binary.BigEndian.PutUint16(lenBuf[:], uint16(len(tcpReq)))
	_, _ = tcpConn.Write(lenBuf[:])
	_, _ = tcpConn.Write(tcpReq)
	if _, err := io.ReadFull(tcpConn, lenBuf[:]); err != nil {
		t.Fatalf("read tcp len: %v", err)
	}
	tcpResp := make([]byte, binary.BigEndian.Uint16(lenBuf[:]))
	if _, err := io.ReadFull(tcpConn, tcpResp); err != nil {
		t.Fatalf("read tcp body: %v", err)
	}
	if binary.BigEndian.Uint16(tcpResp[0:2]) != 0x3333 {
		t.Fatalf("TCP txid mismatch")
	}
	rcode, ips, err = ParseARecords(tcpResp)
	if err != nil || rcode != dnsRcodeNoError || len(ips) != 1 || ips[0].String() != "1.2.3.4" {
		t.Fatalf("expected fallback 1.2.3.4 over TCP, got rcode=%d ips=%v err=%v", rcode, ips, err)
	}
	if fallbackCalls.Load() != 1 {
		t.Fatalf("expected 1 fallback DoH call, got %d", fallbackCalls.Load())
	}

	// 4. Gate CLOSED -> REFUSED immediately (fail-closed)
	gateOpen.Store(false)
	closedResp := udpQuery(BuildDNSQuery(0x4444, "example.com", dnsTypeA))
	rcode, _, _ = ParseARecords(closedResp)
	if rcode != dnsRcodeRefused {
		t.Fatalf("expected REFUSED when gate closed, got rcode=%d", rcode)
	}

	stats := gate.Stats()
	if !stats.Running || stats.AAAABlocked != 1 || stats.RefusedRequests != 1 || stats.DoHForwarded != 2 {
		t.Errorf("unexpected DNSGate stats: %+v", stats)
	}
}

func TestDNSGate_RefusesDirectDoHWithoutListenerPort(t *testing.T) {
	gate := NewDNSGate(DNSGateConfig{})
	q := BuildDNSQuery(0x5555, "example.com", dnsTypeA)
	_, err := gate.ExchangeDNS(context.Background(), config.CageDevice{
		ID:           "cage_noport",
		Name:         "no-port",
		IP:           "192.168.1.90",
		ListenerPort: 0,
		Enabled:      true,
	}, q)
	if err == nil {
		t.Fatal("expected ExchangeDNS to fail closed when ListenerPort is 0")
	}
}

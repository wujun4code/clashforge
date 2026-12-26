package cage

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/rs/zerolog/log"
	"github.com/wujun4code/clashforge/internal/config"
)

const (
	dnsTypeA    uint16 = 1
	dnsTypeAAAA uint16 = 28
	dnsClassIN  uint16 = 1

	dnsRcodeNoError  uint8 = 0
	dnsRcodeFormErr  uint8 = 1
	dnsRcodeServFail uint8 = 2
	dnsRcodeRefused  uint8 = 5

	maxDNSPacketSize = 65535
)

// DefaultDoHUpstreams are pure-IP DoH endpoints so Go's HTTP client never
// performs any router-local DNS lookup when dialing through the locked proxy.
var DefaultDoHUpstreams = []string{
	"https://1.1.1.1/dns-query",
	"https://8.8.8.8/dns-query",
}

// DNSGateConfig configures the independent router-side Cage DNS Gate.
type DNSGateConfig struct {
	ListenAddr       string
	Upstreams        []string
	RequestTimeout   time.Duration
	EnforceGateOpen  bool
	IsGateOpen       func(deviceID string) bool
	TransportFactory func(device config.CageDevice) http.RoundTripper
}

// DNSGateStats exposes lightweight operational metrics for Cage DNS Gate.
type DNSGateStats struct {
	Running         bool   `json:"running"`
	ListenAddr      string `json:"listen_addr"`
	QueriesTotal    uint64 `json:"queries_total"`
	AAAABlocked     uint64 `json:"aaaa_blocked"`
	DoHForwarded    uint64 `json:"doh_forwarded"`
	DoHErrors       uint64 `json:"doh_errors"`
	RefusedRequests uint64 `json:"refused_requests"`
}

// DNSGate is an independent UDP+TCP DNS listener (default :1054) dedicated
// exclusively to Cage-mode devices. It never touches Mihomo's shared :1053
// resolver, never returns fake-ip, drops AAAA with empty NOERROR (1:1 with
// Claude Cage Egress.ExchangeDNS), and tunnels all other queries via DoH
// strictly through each device's locked Mihomo loopback listener.
type DNSGate struct {
	cfg DNSGateConfig

	mu           sync.RWMutex
	devicesByIP  map[string]config.CageDevice
	clientsByKey map[string]*http.Client
	udpConn      net.PacketConn
	tcpListener  net.Listener
	running      bool
	cancel       context.CancelFunc
	wg           sync.WaitGroup

	queriesTotal    atomic.Uint64
	aaaaBlocked     atomic.Uint64
	dohForwarded    atomic.Uint64
	dohErrors       atomic.Uint64
	refusedRequests atomic.Uint64
}

// NewDNSGate creates a new Cage DNS Gate instance.
func NewDNSGate(cfg DNSGateConfig) *DNSGate {
	if strings.TrimSpace(cfg.ListenAddr) == "" {
		cfg.ListenAddr = fmt.Sprintf("0.0.0.0:%d", config.DefaultCageDNSPort)
	}
	if len(cfg.Upstreams) == 0 {
		cfg.Upstreams = append([]string{}, DefaultDoHUpstreams...)
	}
	if cfg.RequestTimeout <= 0 {
		cfg.RequestTimeout = 8 * time.Second
	}
	return &DNSGate{
		cfg:          cfg,
		devicesByIP:  map[string]config.CageDevice{},
		clientsByKey: map[string]*http.Client{},
	}
}

// UpdateDevices updates the routing table mapping Cage VM IPv4 -> CageDevice.
func (g *DNSGate) UpdateDevices(devices []config.CageDevice) {
	g.mu.Lock()
	defer g.mu.Unlock()

	next := make(map[string]config.CageDevice, len(devices))
	for _, d := range devices {
		if !d.Enabled {
			continue
		}
		ip := strings.TrimSpace(d.IP)
		if ip == "" {
			continue
		}
		next[ip] = d
	}
	g.devicesByIP = next

	// Reset cached HTTP clients so updated listener ports take effect immediately.
	for _, c := range g.clientsByKey {
		if tr, ok := c.Transport.(*http.Transport); ok {
			tr.CloseIdleConnections()
		}
	}
	g.clientsByKey = map[string]*http.Client{}
}

// Start binds UDP and TCP listeners and starts serving DNS queries.
func (g *DNSGate) Start(ctx context.Context) error {
	g.mu.Lock()
	defer g.mu.Unlock()

	if g.running {
		return nil
	}

	udpConn, err := net.ListenPacket("udp4", g.cfg.ListenAddr)
	if err != nil {
		return fmt.Errorf("cage dns gate listen udp %s: %w", g.cfg.ListenAddr, err)
	}

	tcpListenAddr := g.cfg.ListenAddr
	// If caller passed ":0" (e.g. in tests), bind TCP on the same ephemeral port if possible,
	// or fall back to ":0".
	tcpListener, err := net.Listen("tcp4", tcpListenAddr)
	if err != nil {
		_ = udpConn.Close()
		return fmt.Errorf("cage dns gate listen tcp %s: %w", tcpListenAddr, err)
	}

	runCtx, cancel := context.WithCancel(ctx)
	g.udpConn = udpConn
	g.tcpListener = tcpListener
	g.cancel = cancel
	g.running = true

	g.wg.Add(2)
	go g.serveUDP(runCtx, udpConn)
	go g.serveTCP(runCtx, tcpListener)

	log.Info().
		Str("udp_addr", udpConn.LocalAddr().String()).
		Str("tcp_addr", tcpListener.Addr().String()).
		Strs("upstreams", g.cfg.Upstreams).
		Msg("cage/dns_gate: 独立 Cage DNS Gate 已启动")

	return nil
}

// Stop shuts down both UDP and TCP listeners and waits for active handlers.
func (g *DNSGate) Stop() error {
	g.mu.Lock()
	if !g.running {
		g.mu.Unlock()
		return nil
	}
	g.running = false
	cancel := g.cancel
	udpConn := g.udpConn
	tcpListener := g.tcpListener
	g.udpConn = nil
	g.tcpListener = nil
	g.cancel = nil
	for _, c := range g.clientsByKey {
		if tr, ok := c.Transport.(*http.Transport); ok {
			tr.CloseIdleConnections()
		}
	}
	g.clientsByKey = map[string]*http.Client{}
	g.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	var errs []error
	if udpConn != nil {
		if err := udpConn.Close(); err != nil && !errors.Is(err, net.ErrClosed) {
			errs = append(errs, err)
		}
	}
	if tcpListener != nil {
		if err := tcpListener.Close(); err != nil && !errors.Is(err, net.ErrClosed) {
			errs = append(errs, err)
		}
	}
	g.wg.Wait()
	return errors.Join(errs...)
}

// BoundUDPAddr returns the active UDP listen address, or empty if not running.
func (g *DNSGate) BoundUDPAddr() string {
	g.mu.RLock()
	defer g.mu.RUnlock()
	if g.udpConn == nil {
		return ""
	}
	return g.udpConn.LocalAddr().String()
}

// BoundTCPAddr returns the active TCP listen address, or empty if not running.
func (g *DNSGate) BoundTCPAddr() string {
	g.mu.RLock()
	defer g.mu.RUnlock()
	if g.tcpListener == nil {
		return ""
	}
	return g.tcpListener.Addr().String()
}

// Stats returns a snapshot of DNS Gate counters and status.
func (g *DNSGate) Stats() DNSGateStats {
	g.mu.RLock()
	running := g.running
	addr := g.cfg.ListenAddr
	if g.udpConn != nil {
		addr = g.udpConn.LocalAddr().String()
	}
	g.mu.RUnlock()

	return DNSGateStats{
		Running:         running,
		ListenAddr:      addr,
		QueriesTotal:    g.queriesTotal.Load(),
		AAAABlocked:     g.aaaaBlocked.Load(),
		DoHForwarded:    g.dohForwarded.Load(),
		DoHErrors:       g.dohErrors.Load(),
		RefusedRequests: g.refusedRequests.Load(),
	}
}

func (g *DNSGate) serveUDP(ctx context.Context, conn net.PacketConn) {
	defer g.wg.Done()
	buf := make([]byte, 4096)
	for {
		n, addr, err := conn.ReadFrom(buf)
		if err != nil {
			if ctx.Err() != nil || errors.Is(err, net.ErrClosed) {
				return
			}
			continue
		}
		packet := append([]byte(nil), buf[:n]...)
		g.wg.Add(1)
		go func(pkt []byte, remote net.Addr) {
			defer g.wg.Done()
			resp := g.handlePacket(ctx, extractIPFromAddr(remote), pkt)
			if len(resp) > 0 {
				_, _ = conn.WriteTo(resp, remote)
			}
		}(packet, addr)
	}
}

func (g *DNSGate) serveTCP(ctx context.Context, ln net.Listener) {
	defer g.wg.Done()
	for {
		conn, err := ln.Accept()
		if err != nil {
			if ctx.Err() != nil || errors.Is(err, net.ErrClosed) {
				return
			}
			continue
		}
		g.wg.Add(1)
		go func(c net.Conn) {
			defer g.wg.Done()
			defer c.Close()
			g.handleTCPConn(ctx, c)
		}(conn)
	}
}

func (g *DNSGate) handleTCPConn(ctx context.Context, conn net.Conn) {
	_ = conn.SetDeadline(time.Now().Add(15 * time.Second))
	clientIP := extractIPFromAddr(conn.RemoteAddr())

	var lenBuf [2]byte
	if _, err := io.ReadFull(conn, lenBuf[:]); err != nil {
		return
	}
	msgLen := int(binary.BigEndian.Uint16(lenBuf[:]))
	if msgLen < 12 || msgLen > maxDNSPacketSize {
		return
	}
	pkt := make([]byte, msgLen)
	if _, err := io.ReadFull(conn, pkt); err != nil {
		return
	}
	resp := g.handlePacket(ctx, clientIP, pkt)
	if len(resp) == 0 || len(resp) > maxDNSPacketSize {
		return
	}
	binary.BigEndian.PutUint16(lenBuf[:], uint16(len(resp)))
	_, _ = conn.Write(lenBuf[:])
	_, _ = conn.Write(resp)
}

func (g *DNSGate) handlePacket(ctx context.Context, clientIP string, req []byte) []byte {
	g.queriesTotal.Add(1)

	qname, qtype, _, qEnd, err := parseDNSQuestion(req)
	if err != nil {
		if len(req) >= 12 {
			return buildErrorResponse(req, 12, dnsRcodeFormErr)
		}
		return nil
	}

	g.mu.RLock()
	device, ok := g.devicesByIP[clientIP]
	g.mu.RUnlock()

	if !ok || !device.Enabled {
		g.refusedRequests.Add(1)
		return buildErrorResponse(req, qEnd, dnsRcodeRefused)
	}

	if g.cfg.EnforceGateOpen && g.cfg.IsGateOpen != nil && !g.cfg.IsGateOpen(device.ID) {
		g.refusedRequests.Add(1)
		return buildErrorResponse(req, qEnd, dnsRcodeRefused)
	}

	// 1:1 Claude Cage Egress.ExchangeDNS: suppress AAAA with empty NOERROR
	// to prevent IPv6 connection attempts from the isolated VM.
	if qtype == dnsTypeAAAA {
		g.aaaaBlocked.Add(1)
		return buildEmptyNoErrorResponse(req, qEnd)
	}

	g.dohForwarded.Add(1)
	resp, err := g.ExchangeDNS(ctx, device, req)
	if err != nil {
		g.dohErrors.Add(1)
		log.Warn().
			Err(err).
			Str("client_ip", clientIP).
			Str("device", device.Name).
			Str("qname", qname).
			Uint16("qtype", qtype).
			Msg("cage/dns_gate: DoH 解析失败（Fail-Closed，绝不回退共享 DNS）")
		return buildErrorResponse(req, qEnd, dnsRcodeServFail)
	}
	return resp
}

// ExchangeDNS forwards a raw wire-format DNS query as RFC 8484 DoH POST
// strictly through the Cage device's isolated Mihomo proxy listener.
// It is also invoked directly by EgressGate during tunnel self-checks.
func (g *DNSGate) ExchangeDNS(ctx context.Context, device config.CageDevice, wireQuery []byte) ([]byte, error) {
	if len(wireQuery) < 12 {
		return nil, errors.New("wire DNS query shorter than 12 bytes")
	}
	client, err := g.httpClientForDevice(device)
	if err != nil {
		return nil, err
	}

	origID0, origID1 := wireQuery[0], wireQuery[1]
	// RFC 8484 §4.1 recommends zeroing transaction ID in DoH payloads.
	payload := append([]byte(nil), wireQuery...)
	payload[0], payload[1] = 0, 0

	var lastErr error
	for _, endpoint := range g.cfg.Upstreams {
		reqCtx, cancel := context.WithTimeout(ctx, g.cfg.RequestTimeout)
		req, err := http.NewRequestWithContext(reqCtx, http.MethodPost, endpoint, bytes.NewReader(payload))
		if err != nil {
			cancel()
			lastErr = err
			continue
		}
		req.Header.Set("Content-Type", "application/dns-message")
		req.Header.Set("Accept", "application/dns-message")

		resp, err := client.Do(req)
		if err != nil {
			cancel()
			lastErr = fmt.Errorf("doh %s: %w", endpoint, err)
			continue
		}
		body, readErr := io.ReadAll(io.LimitReader(resp.Body, maxDNSPacketSize+1))
		_ = resp.Body.Close()
		cancel()

		if readErr != nil {
			lastErr = fmt.Errorf("doh %s read body: %w", endpoint, readErr)
			continue
		}
		if resp.StatusCode != http.StatusOK {
			lastErr = fmt.Errorf("doh %s status %d", endpoint, resp.StatusCode)
			continue
		}
		if len(body) < 12 || len(body) > maxDNSPacketSize {
			lastErr = fmt.Errorf("doh %s invalid dns response length %d", endpoint, len(body))
			continue
		}

		// Restore client's original transaction ID.
		body[0], body[1] = origID0, origID1
		return body, nil
	}

	if lastErr == nil {
		lastErr = errors.New("no DoH upstreams configured")
	}
	return nil, lastErr
}

func (g *DNSGate) httpClientForDevice(device config.CageDevice) (*http.Client, error) {
	key := fmt.Sprintf("%s:%d", device.ID, device.ListenerPort)
	g.mu.RLock()
	if client, ok := g.clientsByKey[key]; ok {
		g.mu.RUnlock()
		return client, nil
	}
	g.mu.RUnlock()

	var rt http.RoundTripper
	if g.cfg.TransportFactory != nil {
		rt = g.cfg.TransportFactory(device)
	} else {
		if device.ListenerPort <= 0 {
			return nil, fmt.Errorf("cage device %q has no isolated mihomo listener port (refusing direct DoH)", device.Name)
		}
		proxyURL, err := url.Parse(fmt.Sprintf("http://127.0.0.1:%d", device.ListenerPort))
		if err != nil {
			return nil, err
		}
		rt = &http.Transport{
			Proxy:                 http.ProxyURL(proxyURL),
			ForceAttemptHTTP2:     true,
			MaxIdleConns:          16,
			IdleConnTimeout:       60 * time.Second,
			TLSHandshakeTimeout:   6 * time.Second,
			ExpectContinueTimeout: 1 * time.Second,
		}
	}

	client := &http.Client{
		Transport: rt,
		Timeout:   g.cfg.RequestTimeout,
	}

	g.mu.Lock()
	g.clientsByKey[key] = client
	g.mu.Unlock()
	return client, nil
}

func extractIPFromAddr(addr net.Addr) string {
	switch v := addr.(type) {
	case *net.UDPAddr:
		return v.IP.String()
	case *net.TCPAddr:
		return v.IP.String()
	default:
		host, _, err := net.SplitHostPort(addr.String())
		if err != nil {
			return addr.String()
		}
		return host
	}
}

// ─── RFC 1035 Wire Format Helpers ──────────────────────────────────────────

func parseDNSQuestion(pkt []byte) (qname string, qtype, qclass uint16, questionEnd int, err error) {
	if len(pkt) < 12 {
		return "", 0, 0, 0, errors.New("dns packet too short")
	}
	qdCount := binary.BigEndian.Uint16(pkt[4:6])
	if qdCount == 0 {
		return "", 0, 0, 0, errors.New("dns packet has zero questions")
	}
	name, offset, err := readDNSName(pkt, 12, 0)
	if err != nil {
		return "", 0, 0, 0, err
	}
	if offset+4 > len(pkt) {
		return "", 0, 0, 0, errors.New("dns question truncated")
	}
	qtype = binary.BigEndian.Uint16(pkt[offset : offset+2])
	qclass = binary.BigEndian.Uint16(pkt[offset+2 : offset+4])
	return name, qtype, qclass, offset + 4, nil
}

func readDNSName(pkt []byte, offset int, depth int) (string, int, error) {
	if depth > 16 {
		return "", 0, errors.New("dns name compression loop")
	}
	var labels []string
	jumped := false
	origNext := 0

	for {
		if offset >= len(pkt) {
			return "", 0, errors.New("dns name out of bounds")
		}
		length := int(pkt[offset])
		if length == 0 {
			if !jumped {
				origNext = offset + 1
			}
			break
		}
		if length&0xC0 == 0xC0 {
			if offset+1 >= len(pkt) {
				return "", 0, errors.New("dns compression pointer truncated")
			}
			ptr := int(binary.BigEndian.Uint16(pkt[offset:offset+2]) & 0x3FFF)
			if !jumped {
				origNext = offset + 2
				jumped = true
			}
			subName, _, err := readDNSName(pkt, ptr, depth+1)
			if err != nil {
				return "", 0, err
			}
			if subName != "" {
				labels = append(labels, subName)
			}
			break
		}
		if length > 63 || offset+1+length > len(pkt) {
			return "", 0, errors.New("invalid dns label length")
		}
		labels = append(labels, string(pkt[offset+1:offset+1+length]))
		offset += 1 + length
	}
	return strings.Join(labels, "."), origNext, nil
}

func buildEmptyNoErrorResponse(req []byte, questionEnd int) []byte {
	return buildErrorResponse(req, questionEnd, dnsRcodeNoError)
}

func buildErrorResponse(req []byte, questionEnd int, rcode uint8) []byte {
	if questionEnd < 12 || questionEnd > len(req) {
		questionEnd = 12
	}
	resp := make([]byte, questionEnd)
	// Transaction ID
	resp[0], resp[1] = req[0], req[1]
	// Flags: QR=1, preserve OPCODE + RD, RA=1, set RCODE
	reqFlags := binary.BigEndian.Uint16(req[2:4])
	respFlags := uint16(0x8000) | (reqFlags & 0x7900) | uint16(0x0080) | uint16(rcode&0x0F)
	binary.BigEndian.PutUint16(resp[2:4], respFlags)
	// QDCOUNT
	if questionEnd > 12 {
		binary.BigEndian.PutUint16(resp[4:6], 1)
		copy(resp[12:], req[12:questionEnd])
	}
	// ANCOUNT, NSCOUNT, ARCOUNT = 0
	return resp
}

// BuildDNSQuery constructs a standard RFC 1035 wire query (RD=1, CLASS=IN).
func BuildDNSQuery(id uint16, domain string, qtype uint16) []byte {
	var buf bytes.Buffer
	var hdr [12]byte
	binary.BigEndian.PutUint16(hdr[0:2], id)
	binary.BigEndian.PutUint16(hdr[2:4], 0x0100) // RD=1
	binary.BigEndian.PutUint16(hdr[4:6], 1)      // QDCOUNT=1
	buf.Write(hdr[:])

	trimmed := strings.Trim(strings.TrimSpace(domain), ".")
	if trimmed != "" {
		for _, label := range strings.Split(trimmed, ".") {
			if len(label) > 63 {
				label = label[:63]
			}
			buf.WriteByte(byte(len(label)))
			buf.WriteString(label)
		}
	}
	buf.WriteByte(0)

	var tail [4]byte
	binary.BigEndian.PutUint16(tail[0:2], qtype)
	binary.BigEndian.PutUint16(tail[2:4], dnsClassIN)
	buf.Write(tail[:])
	return buf.Bytes()
}

// ParseARecords parses a wire-format DNS response and extracts RCODE and all IPv4 A records.
func ParseARecords(resp []byte) (rcode uint8, ips []net.IP, err error) {
	if len(resp) < 12 {
		return 0, nil, errors.New("dns response shorter than 12 bytes")
	}
	flags := binary.BigEndian.Uint16(resp[2:4])
	rcode = uint8(flags & 0x0F)
	qdCount := int(binary.BigEndian.Uint16(resp[4:6]))
	anCount := int(binary.BigEndian.Uint16(resp[6:8]))

	offset := 12
	for i := 0; i < qdCount; i++ {
		_, next, err := readDNSName(resp, offset, 0)
		if err != nil {
			return rcode, nil, err
		}
		offset = next + 4
		if offset > len(resp) {
			return rcode, nil, errors.New("dns response truncated in question")
		}
	}

	for i := 0; i < anCount; i++ {
		_, next, err := readDNSName(resp, offset, 0)
		if err != nil {
			return rcode, ips, err
		}
		offset = next
		if offset+10 > len(resp) {
			return rcode, ips, errors.New("dns response truncated in answer header")
		}
		rrType := binary.BigEndian.Uint16(resp[offset : offset+2])
		rrClass := binary.BigEndian.Uint16(resp[offset+2 : offset+4])
		rdLen := int(binary.BigEndian.Uint16(resp[offset+8 : offset+10]))
		offset += 10
		if offset+rdLen > len(resp) {
			return rcode, ips, errors.New("dns response truncated in rdata")
		}
		if rrType == dnsTypeA && rrClass == dnsClassIN && rdLen == 4 {
			ip := net.IPv4(resp[offset], resp[offset+1], resp[offset+2], resp[offset+3])
			ips = append(ips, ip)
		}
		offset += rdLen
	}

	return rcode, ips, nil
}

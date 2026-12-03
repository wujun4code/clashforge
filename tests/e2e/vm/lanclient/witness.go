package main

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"strconv"
	"strings"
	"time"
)

// Query only the guest loopback controller while the exact verified TLS socket
// is held open, before its GET. Do not log controller JSON, endpoints or names.
type connection struct {
	Metadata          struct{ Network, Type, SourceIP, SourcePort, DestinationPort, Host, SniffHost, DNSMode string }
	Chains            []string
	Rule, RulePayload string
}

func witness(rows []connection, source netip.AddrPort, mode, host, node string) error {
	for _, c := range rows {
		m := c.Metadata
		ip, e := netip.ParseAddr(m.SourceIP)
		if e != nil || ip.Unmap() != source.Addr().Unmap() || m.SourcePort != strconv.Itoa(int(source.Port())) || m.DestinationPort != "443" || !strings.EqualFold(m.Type, mode) || m.Network != "tcp" {
			continue
		}
		if m.Host != host || (m.SniffHost != "" && m.SniffHost != host) {
			return errors.New("transparent connection present but hostname mapping differs")
		}
		rule := "other"
		switch c.Rule {
		case "RuleSet", "GeoIP", "GeoSite", "Match", "Domain", "DomainSuffix":
			rule = c.Rule
		}
		// Only public fixture provider labels, never arbitrary rule payloads.
		provider := "other"
		switch c.RulePayload {
		case "private", "proxy", "direct", "lancidr", "cncidr", "google", "pikaqiu":
			provider = c.RulePayload
		}
		dns := "other"
		switch m.DNSMode {
		case "fake-ip", "normal", "mapping":
			dns = m.DNSMode
		}
		leaf := "other"
		if len(c.Chains) > 0 {
			switch c.Chains[0] {
			case node:
				leaf = "expected"
			case "DIRECT":
				leaf = "DIRECT"
			}
		}
		fmt.Printf("transparent connection: inbound=%s rule=%s provider=%s dns=%s leaf=%s\n", mode, rule, provider, dns, leaf)
		if c.Rule == "" || leaf != "expected" {
			return errors.New("exact transparent flow did not match a rule to the verified node")
		}
		return nil
	}
	return errors.New("no controller connection for exact transparent socket")
}

type observe func(context.Context, net.Addr) error

func controllerObserver(mode string) (observe, error) {
	if mode != "tun" && mode != "tproxy" {
		return nil, errors.New("invalid observer mode")
	}
	p, err := strconv.ParseUint(os.Getenv("E2E_CONTROLLER_PORT"), 10, 16)
	if err != nil || p == 0 {
		return nil, errors.New("invalid controller port")
	}
	node := os.Getenv("E2E_EXPECTED_NODE")
	if node == "" {
		node = "Tokyo-AnyTLS"
	}
	return func(ctx context.Context, a net.Addr) error {
		source, e := netip.ParseAddrPort(a.String())
		if e != nil {
			return errors.New("invalid socket source")
		}
		client := http.Client{Transport: &http.Transport{Proxy: nil, DisableKeepAlives: true}, Timeout: 3 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
		req, _ := http.NewRequestWithContext(ctx, "GET", fmt.Sprintf("http://127.0.0.1:%d/connections", p), nil)
		r, e := client.Do(req)
		if e != nil {
			return errors.New("controller connection read failed")
		}
		defer r.Body.Close()
		var data struct{ Connections []connection }
		if r.StatusCode != 200 || json.NewDecoder(io.LimitReader(r.Body, 4<<20)).Decode(&data) != nil {
			return errors.New("invalid controller connections response")
		}
		return witness(data.Connections, source, mode, echoHost, node)
	}, nil
}
func verified(ctx context.Context, raw net.Conn, certs *tls.Config, inspect observe) (net.Conn, error) {
	cfg := &tls.Config{}
	if certs != nil {
		cfg = certs.Clone()
	}
	cfg.ServerName = echoHost
	c := tls.Client(raw, cfg)
	if err := c.HandshakeContext(ctx); err != nil {
		raw.Close()
		return nil, errors.New("certificate or handshake failed")
	}
	if inspect != nil {
		if err := inspect(ctx, c.LocalAddr()); err != nil {
			raw.Close()
			return nil, err
		}
	}
	return c, nil
}
func routerWitness(ctx context.Context, fake string, inspect observe) error {
	addr, e := netip.ParseAddr(fake)
	if e != nil || !addr.Is4() {
		return errors.New("invalid router probe address")
	}
	raw, e := (&net.Dialer{}).DialContext(ctx, "tcp4", net.JoinHostPort(fake, "443"))
	if e != nil {
		return errors.New("router fake-IP TCP connection failed")
	}
	c, e := verified(ctx, raw, nil, inspect)
	if e != nil {
		return e
	}
	return c.Close()
}

package main

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"net/netip"
	"testing"
	"time"

	"github.com/metacubex/gvisor/pkg/tcpip"
	"github.com/metacubex/gvisor/pkg/tcpip/adapters/gonet"
	"github.com/metacubex/gvisor/pkg/tcpip/link/fdbased"
	"github.com/metacubex/gvisor/pkg/tcpip/network/ipv4"
	"github.com/metacubex/gvisor/pkg/tcpip/stack"
	"golang.org/x/net/dns/dnsmessage"
	"golang.org/x/sys/unix"
)

// Two real, independent IP stacks exchange packets over a private Unix
// socketpair. No host TUN, firewall, DNS, TCP listener or network access.
func TestIndependentLANStack(t *testing.T) {
	fds, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_DGRAM|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	endpoint := func(fd int, addr netip.Addr) *stack.Stack {
		t.Helper()
		ep, e := fdbased.New(&fdbased.Options{FDs: []int{fd}, MTU: 1500, ProcessorsPerChannel: 1})
		if e != nil {
			t.Fatal(e)
		}
		s, e := makeStack(ep, addr)
		if e != nil {
			t.Fatal(e)
		}
		t.Cleanup(func() { s.Destroy(); unix.Close(fd) })
		return s
	}
	cli, peer := endpoint(fds[0], clientIP), endpoint(fds[1], gateway)
	fake := netip.MustParseAddr("28.18.0.9")
	if e := peer.AddProtocolAddress(1, tcpip.ProtocolAddress{Protocol: ipv4.ProtocolNumber, AddressWithPrefix: tcpip.AddressWithPrefix{Address: tcpip.AddrFrom4(fake.As4()), PrefixLen: 32}}, stack.AddressProperties{}); e != nil {
		t.Fatal(e)
	}
	addr := destination(gateway, 53)
	dns, err := gonet.DialUDP(peer, &addr, nil, ipv4.ProtocolNumber)
	if err != nil {
		t.Fatal(err)
	}
	defer dns.Close()
	go func() {
		buf := make([]byte, 1500)
		for {
			n, from, e := dns.ReadFrom(buf)
			if e != nil {
				return
			}
			var msg dnsmessage.Message
			if msg.Unpack(buf[:n]) != nil || len(msg.Questions) != 1 || msg.Questions[0].Name.String() != echoHost+"." || from.(*net.UDPAddr).AddrPort().Addr().Unmap() != clientIP {
				continue
			}
			msg.Response = true
			msg.Answers = []dnsmessage.Resource{{Header: dnsmessage.ResourceHeader{Name: msg.Questions[0].Name, Class: dnsmessage.ClassINET, Type: dnsmessage.TypeA, TTL: 30}, Body: &dnsmessage.AResource{A: fake.As4()}}}
			b, e := msg.Pack()
			if e == nil {
				_, _ = dns.WriteTo(b, from)
			}
		}
	}()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	cert := &x509.Certificate{SerialNumber: big.NewInt(1), DNSNames: []string{echoHost}, NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour), KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	der, err := x509.CreateCertificate(rand.Reader, cert, cert, pub, priv)
	if err != nil {
		t.Fatal(err)
	}
	leaf, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	roots := x509.NewCertPool()
	roots.AddCert(leaf)
	trusted := &tls.Config{RootCAs: roots}
	listener, err := gonet.ListenTCP(peer, destination(fake, 443), ipv4.ProtocolNumber)
	if err != nil {
		t.Fatal(err)
	}
	server := http.Server{ErrorLog: log.New(io.Discard, "", 0), Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		address, e := netip.ParseAddrPort(r.RemoteAddr)
		if e != nil || address.Addr().Unmap() != clientIP || r.TLS.ServerName != echoHost {
			http.Error(w, "bad client", 400)
			return
		}
		fmt.Fprintln(w, "198.51.100.9")
	})}
	defer server.Close()
	go func() {
		_ = server.Serve(tls.NewListener(listener, &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: priv}}}))
	}()
	okWitness := func(context.Context, net.Addr) error { return nil }
	for _, tc := range []struct {
		name, pool, direct, proxyNode string
		tls                           *tls.Config
		inspect                       observe
		want                          string
	}{
		{"DNS+verified TLS", "28.18.0.0/16", "203.0.113.9", "", trusted, nil, ""},
		{"DNS not synthetic", "198.18.0.0/16", "203.0.113.9", "", trusted, nil, "LAN DNS did not return an address in the active fake-IP pool"},
		{"bad certificate", "28.18.0.0/16", "203.0.113.9", "", &tls.Config{RootCAs: x509.NewCertPool()}, nil, "LAN transparent HTTPS/TLS failed"},
		{"equal egress without witness", "28.18.0.0/16", "198.51.100.9", "198.51.100.9", trusted, nil, "LAN verified TLS egress equals the direct baseline"},
		{"equal egress without proxy match", "28.18.0.0/16", "198.51.100.9", "", trusted, okWitness, "LAN verified TLS egress equals the direct baseline"},
		{"shared upstream exit with live witness", "28.18.0.0/16", "198.51.100.9", "198.51.100.9", trusted, okWitness, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
			defer cancel()
			var pn netip.Addr
			if tc.proxyNode != "" {
				pn = netip.MustParseAddr(tc.proxyNode)
			}
			err := probe(ctx, cli, netip.MustParsePrefix(tc.pool), netip.MustParseAddr(tc.direct), pn, tc.tls, tc.inspect)
			if tc.want == "" {
				if err != nil {
					t.Fatal(err)
				}
			} else if err == nil || err.Error() != tc.want {
				t.Fatalf("got %v, want %s", err, tc.want)
			}
			if errors.Is(ctx.Err(), context.DeadlineExceeded) {
				t.Fatal("test deadline expired")
			}
		})
	}
}

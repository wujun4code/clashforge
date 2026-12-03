// Test-only, Linux/amd64. OpenWrt does not require CONFIG_NET_NS: this client
// has its own IPv4/TCP/UDP stack. Its only link is a guest netifd LAN device;
// neither DNS nor TLS can open a host socket or consult a proxy environment.
package main

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"strings"
	"sync/atomic"
	"time"

	"github.com/metacubex/gvisor/pkg/tcpip"
	"github.com/metacubex/gvisor/pkg/tcpip/adapters/gonet"
	"github.com/metacubex/gvisor/pkg/tcpip/header"
	"github.com/metacubex/gvisor/pkg/tcpip/link/fdbased"
	"github.com/metacubex/gvisor/pkg/tcpip/network/ipv4"
	"github.com/metacubex/gvisor/pkg/tcpip/stack"
	"github.com/metacubex/gvisor/pkg/tcpip/transport/tcp"
	"github.com/metacubex/gvisor/pkg/tcpip/transport/udp"
	"golang.org/x/sys/unix"
)

const device = "cflanprobe0"
const echoHost = "api.ipify.org"

var gateway = netip.MustParseAddr("192.0.2.249")
var clientIP = netip.MustParseAddr("192.0.2.250")

func makeStack(link stack.LinkEndpoint, ip netip.Addr) (*stack.Stack, error) {
	s := stack.New(stack.Options{NetworkProtocols: []stack.NetworkProtocolFactory{ipv4.NewProtocol}, TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol}})
	if err := s.CreateNIC(1, link); err != nil {
		return nil, errors.New("client link initialization failed")
	}
	addr := tcpip.ProtocolAddress{Protocol: ipv4.ProtocolNumber, AddressWithPrefix: tcpip.AddressWithPrefix{Address: tcpip.AddrFrom4(ip.As4()), PrefixLen: 30}}
	if err := s.AddProtocolAddress(1, addr, stack.AddressProperties{}); err != nil {
		return nil, errors.New("client IP initialization failed")
	}
	s.SetRouteTable([]tcpip.Route{{Destination: header.IPv4EmptySubnet, NIC: 1}})
	return s, nil
}
func destination(ip netip.Addr, p uint16) tcpip.FullAddress {
	return tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4(ip.As4()), Port: p}
}

func probe(ctx context.Context, s *stack.Stack, pool netip.Prefix, direct, proxyNode netip.Addr, certs *tls.Config, inspect observe) error {
	// DNS always travels via UDP/TCP port 53 on the guest's LAN gateway, not
	// the core's private DNS port and not the runner/guest system resolver.
	var queried atomic.Bool // a local hosts-file hit is not gateway DNS evidence
	var witnessed atomic.Bool
	r := net.Resolver{PreferGo: true, Dial: func(ctx context.Context, n, _ string) (net.Conn, error) {
		queried.Store(true)
		peer := destination(gateway, 53)
		switch n {
		case "udp", "udp4":
			return gonet.DialUDP(s, nil, &peer, ipv4.ProtocolNumber)
		case "tcp", "tcp4":
			return gonet.DialContextTCP(ctx, s, peer, ipv4.ProtocolNumber)
		}
		return nil, errors.New("unexpected DNS transport")
	}}
	ips, err := r.LookupNetIP(ctx, "ip4", echoHost+".")
	if err != nil || len(ips) == 0 || !queried.Load() {
		return errors.New("LAN gateway DNS failed")
	}
	ip := ips[0].Unmap()
	if !ip.Is4() || !pool.Contains(ip) {
		return errors.New("LAN DNS did not return an address in the active fake-IP pool")
	}
	var checkedInspect observe
	if inspect != nil {
		checkedInspect = func(ctx context.Context, a net.Addr) error {
			if err := inspect(ctx, a); err != nil {
				return err
			}
			witnessed.Store(true)
			return nil
		}
	}
	tr := &http.Transport{Proxy: nil, DisableKeepAlives: true, DialTLSContext: func(ctx context.Context, _, addr string) (net.Conn, error) {
		if addr != echoHost+":443" {
			return nil, errors.New("unexpected TLS target")
		}
		raw, err := gonet.DialContextTCP(ctx, s, destination(ip, 443), ipv4.ProtocolNumber)
		if err != nil {
			return nil, err
		}
		return verified(ctx, raw, certs, checkedInspect)
	}}
	defer tr.CloseIdleConnections()
	c := http.Client{Transport: tr, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	req, err := http.NewRequestWithContext(ctx, "GET", "https://"+echoHost+"/", nil)
	if err != nil {
		return err
	}
	resp, err := c.Do(req)
	if err != nil {
		return errors.New("LAN transparent HTTPS/TLS failed")
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return errors.New("LAN HTTPS not HTTP 200")
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, 65))
	egress, e := netip.ParseAddr(strings.TrimSpace(string(b)))
	if err != nil || len(b) > 64 || e != nil || !egress.Is4() {
		return errors.New("LAN echo response is not one valid IPv4 address")
	}
	if egress == direct {
		// On a self-hosted runner behind an upstream router sharing the exact
		// same proxy node exit, accept shared egress ONLY when the live Mihomo
		// controller witness proved this exact TLS socket traversed inbound
		// tproxy/tun -> expected proxy leaf AND egress matches the proxy node.
		if !(witnessed.Load() && proxyNode.IsValid() && egress == proxyNode) {
			return errors.New("LAN verified TLS egress equals the direct baseline")
		}
	}
	return nil
}

func run() error {
	if _, err := os.Stat("/etc/openwrt_release"); err != nil {
		return errors.New("requires OpenWrt guest")
	}
	inspect, err := controllerObserver(os.Getenv("E2E_MODE"))
	if err != nil {
		return err
	}
	if len(os.Args) == 3 && os.Args[1] == "router-witness" {
		ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		defer cancel()
		return routerWitness(ctx, os.Args[2], inspect)
	}
	if _, err := os.Stat("/sys/class/net/" + device + "/tun_flags"); err != nil {
		return errors.New("prepared guest LAN link missing")
	}
	pool, err := netip.ParsePrefix(os.Getenv("E2E_FAKE_POOL"))
	if err != nil || !pool.Addr().Is4() || pool.Bits() == 0 {
		return errors.New("invalid active IPv4 fake-IP pool")
	}
	b, err := os.ReadFile("/tmp/cf-snapshot/direct-ip")
	if err != nil {
		return errors.New("missing direct baseline")
	}
	direct, err := netip.ParseAddr(strings.TrimSpace(string(b)))
	if err != nil || !direct.Is4() {
		return errors.New("invalid direct baseline")
	}
	fd, err := unix.Open("/dev/net/tun", unix.O_RDWR|unix.O_CLOEXEC, 0)
	if err != nil {
		return errors.New("guest TUN driver unavailable")
	}
	defer unix.Close(fd)
	ifr, err := unix.NewIfreq(device)
	if err != nil {
		return err
	}
	ifr.SetUint16(unix.IFF_TUN | unix.IFF_NO_PI)
	if err = unix.IoctlIfreq(fd, unix.TUNSETIFF, ifr); err != nil {
		return errors.New("could not attach client to fixture link")
	}
	link, err := fdbased.New(&fdbased.Options{FDs: []int{fd}, MTU: 1500, ProcessorsPerChannel: 1})
	if err != nil {
		return errors.New("client packet endpoint failed")
	}
	s, err := makeStack(link, clientIP)
	if err != nil {
		return err
	}
	defer s.Close()
	var proxyNode netip.Addr
	if rawProxy := strings.TrimSpace(os.Getenv("E2E_PROXY_NODE_IP")); rawProxy != "" {
		if parsed, parseErr := netip.ParseAddr(rawProxy); parseErr == nil && parsed.Is4() {
			proxyNode = parsed
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 35*time.Second)
	defer cancel()
	return probe(ctx, s, pool, direct, proxyNode, nil, inspect)
}
func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	if len(os.Args) == 1 {
		fmt.Println("PASS separate LAN client: gateway DNS, transparent TLS and verified controller witness")
	}
}

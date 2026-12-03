package netfilter

import (
	"fmt"
	"os"
	"strings"
	"testing"
)

func TestReplaceIPv4DNSHandedToOwnedRedirectBeforeTProxy(t *testing.T) {
	for _, redirect := range []bool{false, true} {
		t.Run(fmt.Sprint(redirect), func(t *testing.T) {
			recordFirewallCommands(t)
			if err := (&NftablesBackend{EnableDNSRedirect: redirect, DNSPort: 1053, TProxyPort: 7895}).Apply(); err != nil {
				t.Fatal(err)
			}
			rules := readCommands(t, os.Getenv("QUIC_TEST_NFT"))
			at := strings.Index(rules, "meta nfproto ipv4 fib saddr type != local meta l4proto { tcp, udp } th dport 53 return")
			capture := strings.Index(rules, "tproxy ip to")
			if (at >= 0) != redirect || capture < 0 || at >= capture {
				t.Fatal("invalid DNS handoff relative to TProxy")
			}
			for _, proto := range []string{"tcp", "udp"} {
				if strings.Contains(rules, proto+" dport 53 redirect to :1053") != redirect {
					t.Fatal("nft DNS NAT ownership differs")
				}
			}
		})
	}
}

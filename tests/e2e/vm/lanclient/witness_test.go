package main

import (
	"encoding/json"
	"net/netip"
	"testing"
)

func TestExactTransparentConnection(t *testing.T) {
	var good connection
	err := json.Unmarshal([]byte(`{"metadata":{"network":"tcp","type":"TProxy","sourceIP":"192.0.2.250","sourcePort":"57312","destinationPort":"443","host":"api.ipify.org","dnsMode":"fake-ip"},"rule":"RuleSet","rulePayload":"proxy","chains":["node","selector"]}`), &good)
	if err != nil {
		t.Fatal(err)
	}
	source := netip.MustParseAddrPort("192.0.2.250:57312")
	for _, test := range []struct {
		name   string
		mutate func(*connection)
		want   bool
	}{
		{"captured", func(*connection) {}, true}, {"mixed", func(c *connection) { c.Metadata.Type = "HTTPS" }, false}, {"other socket", func(c *connection) { c.Metadata.SourcePort = "57313" }, false}, {"router not LAN", func(c *connection) { c.Metadata.SourceIP = "127.0.0.1" }, false}, {"different host", func(c *connection) { c.Metadata.Host = "example.com" }, false}, {"unexpected SNI", func(c *connection) { c.Metadata.SniffHost = "example.com" }, false}, {"direct", func(c *connection) { c.Chains = []string{"DIRECT", "selector"} }, false}, {"no rule", func(c *connection) { c.Rule = "" }, false}} {
		t.Run(test.name, func(t *testing.T) {
			c := good
			test.mutate(&c)
			if (witness([]connection{c}, source, "tproxy", echoHost, "node") == nil) != test.want {
				t.Fatal("unexpected verdict")
			}
		})
	}
}

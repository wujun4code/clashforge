package netfilter

import (
	"errors"
	"fmt"
	"os/exec"
	"strconv"
	"strings"

	"github.com/rs/zerolog/log"
)

// applyTProxyPolicyRouting installs the routes needed by both TProxy backends.
// A rendered firewall is not a working interception path until these commands
// succeed. Report failures (including stderr), rather than claiming Apply worked.
// This is not transactional rollback or a global fail-closed guarantee: earlier
// commands and firewall rules may already be installed when an error is returned.
func applyTProxyPolicyRouting(enableIPv6 bool) error {
	full, err := detectPolicyIPCapability()
	if err != nil {
		return err
	}
	if !full {
		log.Warn().Msg("netfilter: ip-full unavailable; applying TProxy policy routing in BusyBox ip compatibility mode (install ip-full for protocol ownership and TUN support)")
	}
	ruleAdd := func(family, mark, table string) []string {
		var args []string
		if family != "" {
			args = append(args, family)
		}
		args = append(args, "rule", "add", "fwmark", mark, "table", table)
		if full {
			// OpenWrt ip-full defaults new rules to proto 0 (unspec). Request
			// protocol boot explicitly so cleanup matches the exact owned protocol.
			args = append(args, "protocol", "boot")
		}
		return args
	}
	commands := [][]string{
		ruleAdd("", fwMark, routeTable),
		{"route", "add", "local", "default", "dev", "lo", "table", routeTable},
	}
	if enableIPv6 {
		commands = append(commands,
			ruleAdd("-6", fwMark, routeTable),
			[]string{"-6", "route", "add", "local", "default", "dev", "lo", "table", routeTable},
		)
	}
	// OUTPUT only marks IPv4 fake-IP destinations, so no IPv6 OUTPUT route.
	commands = append(commands,
		ruleAdd("", fwMarkOutput, routeTableOutput),
		[]string{"route", "add", "local", "default", "dev", "lo", "table", routeTableOutput},
	)
	for _, args := range commands {
		if out, err := exec.Command("ip", args...).CombinedOutput(); err != nil {
			return fmt.Errorf("policy routing ip %s: %w: %s", strings.Join(args, " "), err, strings.TrimSpace(string(out)))
		}
	}
	return nil
}

// cleanupTProxyPolicyRouting removes only ClashForge's exact TProxy policy
// rules and local-loopback default routes in tables 100/101. Unrelated rules,
// foreign protocols (when ip-full is available), rules with extra selectors,
// and non-default routes remain untouched.
func cleanupTProxyPolicyRouting() error {
	full, err := detectPolicyIPCapability()
	if err != nil {
		return err
	}
	var errs []error
	for _, spec := range []struct{ family, mark, table string }{
		{"", fwMark, routeTable}, {"-6", fwMark, routeTable}, {"", fwMarkOutput, routeTableOutput},
	} {
		prefix := []string{}
		if spec.family != "" {
			prefix = append(prefix, spec.family)
		}
		run := func(args ...string) ([]byte, error) {
			args = append(append([]string{}, prefix...), args...)
			out, err := exec.Command("ip", args...).CombinedOutput()
			if err != nil {
				return out, fmt.Errorf("policy cleanup ip %s: %w: %s", strings.Join(args, " "), err, strings.TrimSpace(string(out)))
			}
			return out, nil
		}
		var out []byte
		if full {
			// Numeric output avoids aliases from /etc/iproute2/rt_tables masking
			// our table numbers during exact tuple matching.
			out, err = run("-N", "-d", "-o", "rule", "show")
		} else {
			out, err = run("rule", "show")
			if err != nil && spec.family == "-6" && isIPv6Unsupported(out) {
				continue
			}
		}
		if err != nil {
			errs = append(errs, err)
		} else {
			for _, line := range strings.Split(string(out), "\n") {
				fields := strings.Fields(line)
				explicitBoot := false
				legacyUnspec := false
				if full && len(fields) == 9 && fields[7] == "proto" {
					switch fields[8] {
					case "boot", "3":
						explicitBoot = true
						fields = fields[:7]
					case "unspec", "0":
						// Rules installed by beta.63/64/65 without `protocol boot`
						// carry kernel proto 0 (unspec). Clean them up without
						// touching rules tagged with foreign protocols (e.g. proto 42).
						legacyUnspec = true
						fields = fields[:7]
					default:
						continue
					}
				}
				if len(fields) != 7 || strings.Join(fields[1:], " ") != "from all fwmark "+spec.mark+" lookup "+spec.table {
					continue
				}
				priority := strings.TrimSuffix(fields[0], ":")
				if _, err := strconv.ParseUint(priority, 10, 32); err != nil || !strings.HasSuffix(fields[0], ":") {
					errs = append(errs, fmt.Errorf("invalid TProxy rule priority: %s", line))
					continue
				}
				if full && !legacyUnspec {
					out, err := run("rule", "del", "fwmark", spec.mark, "table", spec.table, "from", "all", "priority", priority, "protocol", "boot")
					if err != nil && policyResourceAbsent(out) && !explicitBoot {
						// Some iproute2 versions omit proto when it is 0 (unspec).
						// Fall back to exact priority+tuple deletion for that legacy rule.
						out, err = run("rule", "del", "fwmark", spec.mark, "table", spec.table, "from", "all", "priority", priority)
					}
					if err != nil && !policyResourceAbsent(out) {
						errs = append(errs, err)
					}
				} else {
					out, err := run("rule", "del", "fwmark", spec.mark, "table", spec.table, "from", "all", "priority", priority)
					if err != nil && !policyResourceAbsent(out) {
						errs = append(errs, err)
					}
				}
			}
		}
		if full {
			out, err = run("-o", "route", "show", "table", spec.table)
		} else {
			out, err = run("route", "show", "table", spec.table)
		}
		if err != nil {
			// An uncreated table is a normal partial-Apply cleanup case.
			if !strings.Contains(string(out), "FIB table does not exist") &&
				!policyResourceAbsent(out) &&
				!(spec.family == "-6" && isIPv6Unsupported(out)) {
				errs = append(errs, err)
			}
			continue
		}
		for _, line := range strings.Split(string(out), "\n") {
			fields := strings.Fields(line)
			if !defaultTProxyRoute(fields, spec.family == "-6") {
				continue
			}
			args := append([]string{"route", "del"}, fields...)
			args = append(args, "table", spec.table)
			out, err := run(args...)
			if err != nil && !policyResourceAbsent(out) {
				errs = append(errs, err)
			}
		}
	}
	return errors.Join(errs...)
}

func policyResourceAbsent(out []byte) bool {
	s := strings.TrimSpace(string(out))
	return s == "RTNETLINK answers: No such file or directory" ||
		s == "RTNETLINK answers: No such process" ||
		strings.Contains(s, "No such file or directory") ||
		strings.Contains(s, "No such process")
}

// Only the local-loopback default created by Apply; unrelated destinations,
// devices, protocols and nondefault metrics in tables 100/101 remain untouched.
func defaultTProxyRoute(fields []string, ipv6 bool) bool {
	if len(fields) < 4 || strings.Join(fields[:4], " ") != "local default dev lo" || (len(fields)-4)%2 != 0 {
		return false
	}
	seen := map[string]bool{}
	for j := 4; j < len(fields); j += 2 {
		key, value := fields[j], fields[j+1]
		if seen[key] {
			return false
		}
		seen[key] = true
		switch key {
		case "proto":
			if value != "boot" && value != "3" {
				return false
			}
		case "scope":
			if value != "host" {
				return false
			}
		case "metric":
			if (!ipv6 && value != "0") || (ipv6 && value != "1024") {
				return false
			}
		case "pref":
			if !ipv6 || value != "medium" {
				return false
			}
		default:
			return false
		}
	}
	return true
}

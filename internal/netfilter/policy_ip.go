package netfilter

import (
	"fmt"
	"os/exec"
	"strings"
)

// inspectPolicyRules strictly requires iproute2's detailed numeric rule output.
// TUN policy routing tags rules with protocol 100 and relies on this probe so
// BusyBox ip cannot mistake foreign resources for owned TUN rules.
func inspectPolicyRules() ([]byte, error) {
	out, err := exec.Command("ip", "-N", "-d", "-o", "rule", "show").CombinedOutput()
	if err != nil {
		return out, policyIPInspectionError("inspect policy routing ip -N -d -o rule show", out, err)
	}
	return out, nil
}

// detectPolicyIPCapability reports whether full iproute2 (ip-full) is available
// for TProxy policy routing. When BusyBox ip is installed instead of ip-full,
// TProxy falls back to BusyBox-compatible rule/route commands (matching only
// ClashForge's dedicated fwmark/table tuples) instead of failing startup on
// stock OpenWrt routers. Non-BusyBox errors (permission denied, missing ip
// binary, broken netlink) still fail closed.
func detectPolicyIPCapability() (full bool, err error) {
	out, inspectErr := inspectPolicyRules()
	if inspectErr == nil {
		return true, nil
	}
	if !isBusyBoxOrLimitedIP(out) {
		return false, inspectErr
	}
	if basicOut, basicErr := exec.Command("ip", "-4", "rule", "show").CombinedOutput(); basicErr != nil {
		return false, fmt.Errorf("inspect policy routing ip -4 rule show: %w: %s", basicErr, strings.TrimSpace(string(basicOut)))
	}
	return false, nil
}

func isBusyBoxOrLimitedIP(out []byte) bool {
	detail := strings.TrimSpace(string(out))
	return strings.Contains(detail, "BusyBox") ||
		strings.Contains(detail, "invalid option") ||
		strings.Contains(detail, "unrecognized option") ||
		strings.Contains(detail, "Option \"-N\" is unknown") ||
		strings.Contains(detail, "Option \"-d\" is unknown")
}

func isIPv6Unsupported(out []byte) bool {
	detail := strings.ToLower(strings.TrimSpace(string(out)))
	return strings.Contains(detail, "address family not supported") ||
		strings.Contains(detail, "protocol not supported")
}

func policyIPInspectionError(operation string, out []byte, err error) error {
	detail := strings.TrimSpace(string(out))
	if isBusyBoxOrLimitedIP(out) {
		return fmt.Errorf("%s: policy routing requires iproute2 protocol ownership support; install ip-full (opkg update && opkg install ip-full), not BusyBox ip: %w: %s", operation, err, detail)
	}
	return fmt.Errorf("%s: %w: %s", operation, err, detail)
}

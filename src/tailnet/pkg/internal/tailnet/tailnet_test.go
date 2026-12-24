//go:build unit

package tailnet_test

import (
	"bytes"
	"encoding/binary"
	"errors"
	"net"
	"net/netip"
	"reflect"
	"testing"

	"github.com/Rasek91/wasm-vm/src/tailnet/pkg/internal/tailnet"
	"github.com/Rasek91/wasm-vm/src/tailnet/pkg/internal/wisp"
	"tailscale.com/health"
	"tailscale.com/net/packet"
	"tailscale.com/tailcfg"
	"tailscale.com/types/netmap"
)

// the one's complement sum folded to 16 bits: 0xffff over data with a correct checksum
func folded(data []byte) (total uint32) {
	for index := 0; index+1 < len(data); index += 2 {
		total += uint32(binary.BigEndian.Uint16(data[index:]))
	}
	if len(data)%2 == 1 {
		total += uint32(data[len(data)-1]) << 8
	}
	for total > 0xffff {
		total = (total >> 16) + (total & 0xffff)
	}
	return
}

// Test if tailnet.EchoPacket returns with the expected output: packets Tailscale's own parser
// takes as echo requests, with the identifier set and valid checksums.
func TestEchoPacketPositive(state *testing.T) {
	type testCase struct {
		Source      netip.Addr
		Destination netip.Addr
		Message     []byte
	}
	positiveCases := []testCase{
		{Source: netip.MustParseAddr("100.101.102.103"), Destination: netip.MustParseAddr("100.64.0.7"), Message: []byte{8, 0, 0xde, 0xad, 0, 0, 0, 3, 'p', 'i', 'n', 'g', '!'}},
		{Source: netip.MustParseAddr("fd7a:115c:a1e0::1"), Destination: netip.MustParseAddr("2001:db8::1"), Message: []byte{128, 0, 0, 0, 0xbe, 0xef, 0, 9, 1, 2, 3, 4}},
	}
	for _, positive := range positiveCases {
		ipPacket, err := tailnet.EchoPacket(positive.Source, positive.Destination, positive.Message, 0x4242)

		if err != nil {
			state.Errorf("Test of tailnet.EchoPacket failed, error: %s", err.Error())
			continue
		}
		var parsed packet.Parsed
		parsed.Decode(ipPacket)
		if !parsed.IsEchoRequest() || parsed.Src.Addr() != positive.Source || parsed.Dst.Addr() != positive.Destination {
			state.Errorf("Test of tailnet.EchoPacket failed, parsed as %s", parsed.String())
			continue
		}
		headerLength := 20
		if positive.Destination.Is6() {
			headerLength = 40
		}
		icmp := ipPacket[headerLength:]
		if binary.BigEndian.Uint16(icmp[4:]) != 0x4242 || !bytes.Equal(icmp[6:], positive.Message[6:]) {
			state.Errorf("Test of tailnet.EchoPacket failed, message: %x", icmp)
		}
		if positive.Destination.Is4() {
			if folded(ipPacket[:20]) != 0xffff || folded(icmp) != 0xffff {
				state.Errorf("Test of tailnet.EchoPacket failed, IPv4 checksums are wrong: %x", ipPacket)
			}
			continue
		}
		pseudo := append([]byte(nil), ipPacket[8:40]...)
		pseudo = binary.BigEndian.AppendUint32(pseudo, uint32(len(icmp)))
		pseudo = append(pseudo, 0, 0, 0, 58)
		if folded(append(pseudo, icmp...)) != 0xffff {
			state.Errorf("Test of tailnet.EchoPacket failed, ICMPv6 checksum is wrong: %x", ipPacket)
		}
	}
}

// Test if tailnet.EchoPacket returns with the expected errors.
func TestEchoPacketNegative(state *testing.T) {
	v4, v6 := netip.MustParseAddr("100.64.0.1"), netip.MustParseAddr("fd7a:115c:a1e0::1")
	negativeCases := []struct {
		Source      netip.Addr
		Destination netip.Addr
		Message     []byte
	}{
		{Source: v4, Destination: v4, Message: []byte{8, 0, 0, 0}},
		{Source: v4, Destination: v4, Message: []byte{0, 0, 0, 0, 0, 0, 0, 0}},
		{Source: v4, Destination: v4, Message: []byte{128, 0, 0, 0, 0, 0, 0, 0}},
		{Source: v6, Destination: v6, Message: []byte{8, 0, 0, 0, 0, 0, 0, 0}},
		{Source: v4, Destination: v6, Message: []byte{128, 0, 0, 0, 0, 0, 0, 0}},
	}
	for _, negative := range negativeCases {
		_, err := tailnet.EchoPacket(negative.Source, negative.Destination, negative.Message, 1)

		if !errors.Is(err, tailnet.ErrNotEcho) {
			state.Errorf("tailnet.EchoPacket(%x) return value was not %v instead: %v", negative.Message, tailnet.ErrNotEcho, err)
		}
	}
}

// Test if tailnet.EchoReply returns with the expected output.
func TestEchoReplyPositive(state *testing.T) {
	for _, addresses := range [][2]string{{"100.64.0.7", "100.101.102.103"}, {"2001:db8::1", "fd7a:115c:a1e0::1"}} {
		source, destination := netip.MustParseAddr(addresses[0]), netip.MustParseAddr(addresses[1])
		requestType, replyType := byte(8), byte(0)
		if source.Is6() {
			requestType, replyType = 128, 129
		}
		ipPacket, err := tailnet.EchoPacket(source, destination, []byte{requestType, 0, 0, 0, 0, 0, 0, 5, 'x'}, 0x1234)

		if err != nil {
			state.Fatalf("Test of tailnet.EchoReply failed, error: %s", err.Error())
		}
		headerLength := 20
		if source.Is6() {
			headerLength = 40
		}
		ipPacket[headerLength] = replyType
		// trailing bytes past the IP length are not part of the message
		ident, message, ok := tailnet.EchoReply(append(ipPacket, 0, 0))
		if !ok || ident != 0x1234 || len(message) != 9 || message[0] != replyType || message[8] != 'x' {
			state.Errorf("Test of tailnet.EchoReply failed, ident: %#x, message: %x, ok: %v", ident, message, ok)
		}
	}
}

// Test if tailnet.EchoReply returns with the expected errors.
func TestEchoReplyNegative(state *testing.T) {
	request, err := tailnet.EchoPacket(netip.MustParseAddr("100.64.0.1"), netip.MustParseAddr("100.64.0.2"), []byte{8, 0, 0, 0, 0, 0, 0, 0}, 1)

	if err != nil {
		state.Fatalf("Test of tailnet.EchoReply failed, error: %s", err.Error())
	}
	udp := append([]byte(nil), request...)
	udp[9] = 17
	negativeCases := [][]byte{nil, {0x45}, request, request[:24], udp, {0x60, 0, 0, 0}}
	for _, negative := range negativeCases {
		if _, _, ok := tailnet.EchoReply(negative); ok {
			state.Errorf("tailnet.EchoReply(%x) return value was not false instead: true", negative)
		}
	}
}

// a tailnet: the node, a peer, an approved exit node (pi), an exit node waiting for approval
// (box, offline) and a subnet router
func testNetworkMap() (networkMap *netmap.NetworkMap) {
	online, offline := true, false
	prefixes := func(values ...string) (list []netip.Prefix) {
		for _, value := range values {
			list = append(list, netip.MustParsePrefix(value))
		}
		return
	}
	networkMap = &netmap.NetworkMap{
		SelfNode: (&tailcfg.Node{Name: "wasm-vm.example.ts.net.", Addresses: prefixes("100.100.1.1/32", "fd7a:115c:a1e0::1/128")}).View(),
		Peers: []tailcfg.NodeView{
			(&tailcfg.Node{ID: 2, StableID: "peer", Name: "laptop.example.ts.net.", Online: &online, Addresses: prefixes("100.100.1.2/32"), AllowedIPs: prefixes("100.100.1.2/32"), Hostinfo: (&tailcfg.Hostinfo{}).View()}).View(),
			(&tailcfg.Node{ID: 3, StableID: "pi", Name: "pi.example.ts.net.", Online: &online, Addresses: prefixes("100.100.1.3/32", "fd7a:115c:a1e0::3/128"), AllowedIPs: prefixes("100.100.1.3/32", "fd7a:115c:a1e0::3/128", "0.0.0.0/0", "::/0"), Hostinfo: (&tailcfg.Hostinfo{RoutableIPs: prefixes("0.0.0.0/0", "::/0")}).View()}).View(),
			(&tailcfg.Node{ID: 4, StableID: "box", Name: "box.example.ts.net.", Online: &offline, Addresses: prefixes("100.100.1.4/32"), AllowedIPs: prefixes("100.100.1.4/32"), Hostinfo: (&tailcfg.Hostinfo{RoutableIPs: prefixes("0.0.0.0/0", "::/0")}).View()}).View(),
			(&tailcfg.Node{ID: 5, StableID: "router", Name: "router.example.ts.net.", Online: &online, Addresses: prefixes("100.100.1.5/32"), AllowedIPs: prefixes("100.100.1.5/32", "192.168.77.0/24"), Hostinfo: (&tailcfg.Hostinfo{}).View()}).View(),
		},
	}
	return
}

// Test if tailnet.ExitNodes, tailnet.ResolveExitNode and tailnet.Route return with the expected
// output.
func TestExitNodesPositive(state *testing.T) {
	networkMap := testNetworkMap()
	expected := []tailnet.ExitNode{{Name: "box", Online: false, Approved: false}, {Name: "pi", Online: true, Approved: true}}
	if exitNodes := tailnet.ExitNodes(networkMap); !reflect.DeepEqual(exitNodes, expected) {
		state.Errorf("tailnet.ExitNodes return value was not %+v instead: %+v", expected, exitNodes)
	}
	for _, wanted := range []string{"auto", "pi", "PI", "pi.example.ts.net", "100.100.1.3", "fd7a:115c:a1e0::3"} {
		id, err := tailnet.ResolveExitNode(networkMap, wanted)

		if err != nil || id != "pi" {
			state.Errorf("tailnet.ResolveExitNode(%q) return value was not pi instead: %q, error: %v", wanted, id, err)
		}
	}
	if id, err := tailnet.ResolveExitNode(networkMap, ""); err != nil || id != "" {
		state.Errorf("tailnet.ResolveExitNode(\"\") return value was not empty instead: %q, error: %v", id, err)
	}
	routes := []struct {
		ExitNode    tailcfg.StableNodeID
		Destination string
	}{
		{ExitNode: "", Destination: "100.100.1.2"},
		{ExitNode: "", Destination: "100.100.1.1"},
		{ExitNode: "", Destination: "fd7a:115c:a1e0::3"},
		{ExitNode: "", Destination: "192.168.77.9"},
		{ExitNode: "pi", Destination: "1.1.1.1"},
		{ExitNode: "pi", Destination: "2606:4700:4700::1111"},
	}
	for _, route := range routes {
		if err := tailnet.Route(networkMap, route.ExitNode, netip.MustParseAddr(route.Destination)); err != nil {
			state.Errorf("tailnet.Route(%s, %s) return value was not nil instead: %v", route.ExitNode, route.Destination, err)
		}
	}
	if short := tailnet.ShortName("pi.example.ts.net."); short != "pi" {
		state.Errorf("tailnet.ShortName return value was not pi instead: %q", short)
	}
}

// Test if tailnet.ResolveExitNode and tailnet.Route return with the expected errors.
func TestExitNodesNegative(state *testing.T) {
	networkMap := testNetworkMap()
	for _, wanted := range []string{"box", "laptop", "nosuch", "100.100.9.9"} {
		if _, err := tailnet.ResolveExitNode(networkMap, wanted); !errors.Is(err, tailnet.ErrNoExitNode) {
			state.Errorf("tailnet.ResolveExitNode(%q) return value was not %v instead: %v", wanted, tailnet.ErrNoExitNode, err)
		}
	}
	// no approved exit node online
	offlineMap := testNetworkMap()
	offlineMap.Peers = offlineMap.Peers[:1]
	if _, err := tailnet.ResolveExitNode(offlineMap, "auto"); !errors.Is(err, tailnet.ErrNoExitNode) {
		state.Errorf("tailnet.ResolveExitNode(auto) return value was not %v instead: %v", tailnet.ErrNoExitNode, err)
	}
	routes := []struct {
		ExitNode    tailcfg.StableNodeID
		Destination string
	}{
		{ExitNode: "", Destination: "1.1.1.1"},
		{ExitNode: "", Destination: "2606:4700:4700::1111"},
		{ExitNode: "", Destination: "100.100.1.9"},
		{ExitNode: "box", Destination: "1.1.1.1"},
	}
	for _, route := range routes {
		if err := tailnet.Route(networkMap, route.ExitNode, netip.MustParseAddr(route.Destination)); err == nil {
			state.Errorf("tailnet.Route(%s, %s) return value was nil", route.ExitNode, route.Destination)
		}
	}
	if err := tailnet.Route(nil, "", netip.MustParseAddr("100.100.1.2")); !errors.Is(err, tailnet.ErrNotRunning) {
		state.Errorf("tailnet.Route(nil) return value was not %v instead: %v", tailnet.ErrNotRunning, err)
	}
}

// Test if tailnet.Warnings returns with the expected output: the warnings that matter in the page,
// by code, without those about updates and the OS's networking.
func TestWarningsPositive(state *testing.T) {
	healthState := &health.State{Warnings: map[health.WarnableCode]health.UnhealthyState{
		"update-available":  {Title: "Update available", Severity: health.SeverityLow},
		"no-udp4-bind":      {Title: "NAT traversal setup failure", Severity: health.SeverityMedium},
		"no-derp-home":      {Title: "No home relay server", Text: "no relay", Severity: health.SeverityMedium, ImpactsConnectivity: true},
		"login-state":       {Title: "Logged out", Text: "You are logged out. The last login error was: dial failed", Severity: health.SeverityMedium},
		"derp-region-error": {Title: "Relay server error", Text: "region 4", Severity: health.SeverityLow},
	}}
	expected := []tailnet.Warning{
		{Code: "derp-region-error", Title: "Relay server error", Text: "region 4", Severity: "low", ImpactsConnectivity: false},
		{Code: "login-state", Title: "Logged out", Text: "You are logged out. The last login error was: dial failed", Severity: "medium", ImpactsConnectivity: false},
		{Code: "no-derp-home", Title: "No home relay server", Text: "no relay", Severity: "medium", ImpactsConnectivity: true},
	}
	warnings := tailnet.Warnings(healthState)
	if !reflect.DeepEqual(warnings, expected) {
		state.Errorf("Test of tailnet.Warnings failed, got %+v, expected %+v", warnings, expected)
	}
	if warnings = tailnet.Warnings(&health.State{Warnings: nil}); warnings != nil {
		state.Errorf("Test of tailnet.Warnings failed, got %+v for no warnings", warnings)
	}
}

// peerConn is a connection from the tailnet.
type peerConn struct {
	net.Conn
}

func (conn peerConn) CloseWrite() (err error) {
	return
}

// Test if tailnet.Ports hands over the connections to a port that is listened on, with who made
// them: a machine's name if the tailnet has one for the address.
func TestPortsPositive(state *testing.T) {
	ports := tailnet.NewPorts(func(address netip.Addr) string {
		return tailnet.PeerName(testNetworkMap(), address)
	})
	positiveCases := []struct {
		Source   string
		Expected string
	}{
		{Source: "100.100.1.2:50000", Expected: "100.100.1.2:50000 (laptop)"},
		{Source: "[fd7a:115c:a1e0::3]:50001", Expected: "[fd7a:115c:a1e0::3]:50001 (pi)"},
		{Source: "100.100.1.1:50002", Expected: "100.100.1.1:50002 (wasm-vm)"},
		// behind a subnet router
		{Source: "192.168.77.4:50003", Expected: "192.168.77.4:50003"},
	}
	var asked []string
	var taken []wisp.TCPConn
	stop := ports.Listen(2222, func(from string) (take func(conn wisp.TCPConn)) {
		asked = append(asked, from)
		take = func(conn wisp.TCPConn) {
			taken = append(taken, conn)
		}
		return
	})
	destination := netip.MustParseAddrPort("100.100.1.1:2222")
	for index, positive := range positiveCases {
		handler, intercept := ports.Flow(netip.MustParseAddrPort(positive.Source), destination)
		if handler == nil || !intercept {
			state.Fatalf("tailnet.Ports.Flow refused %s", positive.Source)
		}
		conn := peerConn{}
		handler(conn)
		if len(taken) != index+1 || taken[index] != conn || asked[index] != positive.Expected {
			state.Errorf("tailnet.Ports.Flow should say %q, taken: %d, asked: %q", positive.Expected, len(taken), asked)
		}
	}
	stop()
	if handler, intercept := ports.Flow(netip.MustParseAddrPort("100.100.1.2:50000"), destination); handler != nil || !intercept {
		state.Error("tailnet.Ports.Flow still takes connections after stop")
	}
}

// Test if tailnet.Ports refuses, and never leaves to netstack, a port nobody listens on and a
// connection that isn't wanted.
func TestPortsNegative(state *testing.T) {
	ports := tailnet.NewPorts(func(address netip.Addr) string {
		return tailnet.PeerName(nil, address)
	})
	source := netip.MustParseAddrPort("100.100.1.2:50000")
	ports.Listen(2222, func(from string) (take func(conn wisp.TCPConn)) {
		if from != source.String() {
			state.Errorf("The connection should be from %s, from: %s", source, from)
		}
		return
	})
	for _, destination := range []string{"100.100.1.1:22", "100.100.1.1:2223", "[fd7a:115c:a1e0::1]:80", "100.100.1.1:2222"} {
		handler, intercept := ports.Flow(source, netip.MustParseAddrPort(destination))

		if handler != nil || !intercept {
			state.Errorf("tailnet.Ports.Flow did not refuse %s", destination)
		}
	}
}

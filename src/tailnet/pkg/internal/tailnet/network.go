package tailnet

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"strings"

	"github.com/Rasek91/wasm-vm/src/tailnet/pkg/internal/wisp"
	"tailscale.com/ipn"
	"tailscale.com/net/tsaddr"
)

// the node's Network for the Wisp server (wisp.Network)

func (node *Node) route(destination netip.Addr) (err error) {
	if node.backend.State() != ipn.Running {
		err = fmt.Errorf("%w: %w", wisp.ErrUnreachable, ErrNotRunning)
		return
	}
	routeErr := Route(node.backend.NetMapWithPeers(), node.backend.Prefs().ExitNodeID(), destination)
	if routeErr != nil {
		err = fmt.Errorf("%w: %w", wisp.ErrUnreachable, routeErr)
	}
	return
}

func isServiceIP(destination netip.Addr) (isService bool) {
	isService = destination == serviceIP || destination == tsaddr.TailscaleServiceIPv6()
	return
}

// classify maps netstack's connect errors (gVisor's tcpip errors as text) onto the Wisp server's.
func classify(err error) (classified error) {
	text := err.Error()
	switch {
	case
		errors.Is(err, context.DeadlineExceeded),
		strings.Contains(text, "timed out"):
		classified = fmt.Errorf("%w: %w", wisp.ErrTimeout, err)
	case strings.Contains(text, "refused"):
		classified = fmt.Errorf("%w: %w", wisp.ErrRefused, err)
	case
		strings.Contains(text, "no route"),
		strings.Contains(text, "unreachable"):
		classified = fmt.Errorf("%w: %w", wisp.ErrUnreachable, err)
	default:
		classified = err
	}
	return
}

func (node *Node) DialTCP(ctx context.Context, destination netip.AddrPort) (conn wisp.TCPConn, err error) {
	if isServiceIP(destination.Addr()) && destination.Port() == 53 {
		conn = node.dialDNSTCP()
		return
	}
	err = node.route(destination.Addr())

	if err != nil {
		return
	}
	tcpConn, dialErr := node.netstack.DialContextTCP(ctx, destination)

	if err = dialErr; err != nil {
		err = classify(err)
		return
	}
	conn = tcpConn
	return
}

func (node *Node) DialUDP(ctx context.Context, destination netip.AddrPort) (conn net.Conn, err error) {
	if isServiceIP(destination.Addr()) && destination.Port() == 53 {
		conn = node.dialDNS()
		return
	}
	err = node.route(destination.Addr())

	if err != nil {
		return
	}
	udpConn, dialErr := node.netstack.DialContextUDP(ctx, destination)

	if err = dialErr; err != nil {
		err = classify(err)
		return
	}
	conn = udpConn
	return
}

func (node *Node) DialICMP(ctx context.Context, destination netip.Addr) (conn net.Conn, err error) {
	err = node.route(destination)

	if err != nil {
		return
	}
	var source netip.Addr
	if networkMap := node.backend.NetMapWithPeers(); networkMap != nil {
		for _, prefix := range networkMap.GetAddresses().All() {
			if prefix.Addr().Is6() == destination.Is6() {
				source = prefix.Addr()
				break
			}
		}
	}
	if !source.IsValid() {
		err = fmt.Errorf("%w: %w", wisp.ErrUnreachable, ErrNoAddress)
		return
	}
	node.mutex.Lock()
	defer node.mutex.Unlock()
	for node.nextIdent == 0 || node.pingers[node.nextIdent] != nil {
		node.nextIdent++
	}
	ping := &pingConn{node: node, ident: node.nextIdent, source: source, destination: destination, replies: make(chan []byte, 16)}
	ping.ctx, ping.cancel = context.WithCancel(context.Background())
	node.pingers[ping.ident] = ping
	node.nextIdent++
	conn = ping
	return
}

func (node *Node) ICMPFamilies() (families byte) {
	families = wisp.ICMPIPv4 | wisp.ICMPIPv6
	return
}

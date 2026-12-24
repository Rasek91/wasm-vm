package wisp

import (
	"context"
	"net"
	"net/netip"
)

// Network is where the streams go: the tailnet (pkg/internal/tailnet), or a test's loopback.
// Errors that wrap ErrUnreachable, ErrRefused or ErrTimeout tell the client why a connect failed.
type Network interface {
	// a TCP connection; its CloseWrite sends the FIN
	DialTCP(ctx context.Context, address netip.AddrPort) (conn TCPConn, err error)
	// a connected UDP socket: one Write or Read per datagram
	DialUDP(ctx context.Context, address netip.AddrPort) (conn net.Conn, err error)
	// ICMP echo: each Write is an echo request (ICMP or ICMPv6 message: type, code, checksum,
	// identifier, sequence, data; the network sets the identifier and checksum), each Read an
	// echo reply to one of them
	DialICMP(ctx context.Context, address netip.Addr) (conn net.Conn, err error)
	// the families DialICMP can ping (ICMPIPv4 | ICMPIPv6)
	ICMPFamilies() (families byte)
	// lets others connect to `port` of this end of the network until `stop`: `incoming` is asked for
	// each connection, and gets it with what it returns, or refuses it with nil. `where`: the
	// addresses others connect to
	Listen(port uint16, incoming Incoming) (where string, stop func(), err error)
}

// Incoming decides about a connection that `from` makes to a port listened on.
type Incoming func(from string) (take func(conn TCPConn))

// TCPConn is a TCP connection that can half-close.
type TCPConn interface {
	net.Conn
	CloseWrite() error
}

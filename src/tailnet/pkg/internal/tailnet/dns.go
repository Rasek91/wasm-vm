package tailnet

import (
	"context"
	"encoding/binary"
	"io"
	"net"
	"net/netip"
	"time"
)

// the resolver's address for the guest: Tailscale's own, as on any node
var serviceIP = netip.MustParseAddr("100.100.100.100")

const dnsTimeout = 10 * time.Second

func (node *Node) query(ctx context.Context, query []byte, family string) (reply []byte, err error) {
	ctx, cancel := context.WithTimeout(ctx, dnsTimeout)
	defer cancel()
	from := netip.AddrPortFrom(netip.AddrFrom4([4]byte{127, 0, 0, 1}), 53)
	reply, err = node.dns.Query(ctx, query, family, from)
	return
}

func (node *Node) dialDNS() (conn *dnsConn) {
	conn = &dnsConn{node: node, replies: make(chan []byte, 16)}
	conn.ctx, conn.cancel = context.WithCancel(context.Background())
	return
}

func (conn *dnsConn) Write(query []byte) (n int, err error) {
	query = append([]byte(nil), query...)
	// resolver
	go func() {
		reply, queryErr := conn.node.query(conn.ctx, query, "udp")
		if queryErr != nil {
			conn.node.logger.Debug("Could not resolve", "error", queryErr)
			return
		}
		select {
		case conn.replies <- reply:
		case <-conn.ctx.Done():
		}
	}()
	n = len(query)
	return
}

func (conn *dnsConn) Read(data []byte) (n int, err error) {
	select {
	case reply := <-conn.replies:
		n = copy(data, reply)
	case <-conn.ctx.Done():
		err = net.ErrClosed
	}
	return
}

func (conn *dnsConn) Close() (err error) {
	conn.cancel()
	return
}

func (conn *dnsConn) LocalAddr() (addr net.Addr) {
	addr = address{network: "udp", value: "dns"}
	return
}

func (conn *dnsConn) RemoteAddr() (addr net.Addr) {
	addr = address{network: "udp", value: netip.AddrPortFrom(serviceIP, 53).String()}
	return
}

func (conn *dnsConn) SetDeadline(deadline time.Time) (err error) {
	return
}

func (conn *dnsConn) SetReadDeadline(deadline time.Time) (err error) {
	return
}

func (conn *dnsConn) SetWriteDeadline(deadline time.Time) (err error) {
	return
}

// dialDNSTCP is DNS over TCP: queries and replies with two-byte lengths, one at a time.
func (node *Node) dialDNSTCP() (conn dnsTCPConn) {
	client, server := net.Pipe()
	conn = dnsTCPConn{Conn: client}
	// resolver
	go func() {
		defer func() {
			if closeErr := server.Close(); closeErr != nil {
				node.logger.Debug("Could not close DNS pipe", "error", closeErr)
			}
		}()
		for {
			query, readErr := readDNS(server)
			if readErr != nil {
				return
			}
			reply, queryErr := node.query(context.Background(), query, "tcp")
			if queryErr != nil {
				node.logger.Debug("Could not resolve", "error", queryErr)
				return
			}
			if _, writeErr := server.Write(binary.BigEndian.AppendUint16(nil, uint16(len(reply)))); writeErr != nil {
				return
			}
			if _, writeErr := server.Write(reply); writeErr != nil {
				return
			}
		}
	}()
	return
}

func readDNS(reader io.Reader) (message []byte, err error) {
	length := make([]byte, 2)
	_, err = io.ReadFull(reader, length)

	if err != nil {
		return
	}
	size := binary.BigEndian.Uint16(length)
	if size == 0 {
		err = ErrBadDNSLength
		return
	}
	message = make([]byte, size)
	_, err = io.ReadFull(reader, message)
	return
}

// the guest's FIN: the reply still comes, the stream ends when the guest closes it
func (conn dnsTCPConn) CloseWrite() (err error) {
	return
}

package tailnet

import (
	"encoding/binary"
	"net"
	"net/netip"
	"time"

	"tailscale.com/net/packet"
)

const (
	icmpProtocol   = 1
	icmpv6Protocol = 58
	hopLimit       = 64
)

// EchoPacket is the IPv4 or IPv6 packet that carries the echo request `message` (type, code,
// checksum, identifier, sequence, data; as the engine sends it) from `source` to `destination`,
// with `ident` as its identifier and the checksums set.
func EchoPacket(source netip.Addr, destination netip.Addr, message []byte, ident uint16) (ipPacket []byte, err error) {
	requestType := byte(8)
	if destination.Is6() {
		requestType = 128
	}
	if len(message) < 8 || message[0] != requestType || message[1] != 0 || source.Is6() != destination.Is6() {
		err = ErrNotEcho
		return
	}
	icmp := append([]byte(nil), message...)
	binary.BigEndian.PutUint16(icmp[4:], ident)
	icmp[2], icmp[3] = 0, 0
	if destination.Is4() {
		binary.BigEndian.PutUint16(icmp[2:], checksum(0, icmp))
		header := make([]byte, 20)
		header[0] = 0x45
		binary.BigEndian.PutUint16(header[2:], uint16(20+len(icmp)))
		header[8] = hopLimit
		header[9] = icmpProtocol
		source4, destination4 := source.As4(), destination.As4()
		copy(header[12:], source4[:])
		copy(header[16:], destination4[:])
		binary.BigEndian.PutUint16(header[10:], checksum(0, header))
		ipPacket = append(header, icmp...)
		return
	}
	header := make([]byte, 40)
	header[0] = 0x60
	binary.BigEndian.PutUint16(header[4:], uint16(len(icmp)))
	header[6] = icmpv6Protocol
	header[7] = hopLimit
	source16, destination16 := source.As16(), destination.As16()
	copy(header[8:], source16[:])
	copy(header[24:], destination16[:])
	// the pseudo-header: addresses, upper-layer length, next header
	pseudo := make([]byte, 0, 40)
	pseudo = append(pseudo, header[8:40]...)
	pseudo = binary.BigEndian.AppendUint32(pseudo, uint32(len(icmp)))
	pseudo = append(pseudo, 0, 0, 0, icmpv6Protocol)
	binary.BigEndian.PutUint16(icmp[2:], checksum(sum(0, pseudo), icmp))
	ipPacket = append(header, icmp...)
	return
}

// EchoReply finds the ICMP or ICMPv6 echo reply in an IP packet: its identifier and message.
func EchoReply(ipPacket []byte) (ident uint16, message []byte, ok bool) {
	if len(ipPacket) < 1 {
		return
	}
	switch ipPacket[0] >> 4 {
	case 4:
		if len(ipPacket) < 20 {
			return
		}
		headerLength := int(ipPacket[0]&0x0f) * 4
		total := int(binary.BigEndian.Uint16(ipPacket[2:]))
		if ipPacket[9] != icmpProtocol || headerLength < 20 || total > len(ipPacket) || total < headerLength+8 {
			return
		}
		message = ipPacket[headerLength:total]
		if message[0] != 0 || message[1] != 0 {
			return
		}
	case 6:
		if len(ipPacket) < 40 {
			return
		}
		total := 40 + int(binary.BigEndian.Uint16(ipPacket[4:]))
		if ipPacket[6] != icmpv6Protocol || total > len(ipPacket) || total < 48 {
			return
		}
		message = ipPacket[40:total]
		if message[0] != 129 || message[1] != 0 {
			return
		}
	default:
		return
	}
	message = append([]byte(nil), message...)
	ident = binary.BigEndian.Uint16(message[4:])
	ok = true
	return
}

// the one's complement sum of `data` added to `initial`
func sum(initial uint32, data []byte) (total uint32) {
	total = initial
	for index := 0; index+1 < len(data); index += 2 {
		total += uint32(binary.BigEndian.Uint16(data[index:]))
	}
	if len(data)%2 == 1 {
		total += uint32(data[len(data)-1]) << 8
	}
	return
}

func checksum(initial uint32, data []byte) (value uint16) {
	total := sum(initial, data)
	for total > 0xffff {
		total = (total >> 16) + (total & 0xffff)
	}
	value = ^uint16(total)
	return
}

// inbound takes the echo replies for the node's pingers out of the tailnet's inbound packets.
func (node *Node) inbound(parsed *packet.Parsed) (consumed bool) {
	if !parsed.IsEchoResponse() {
		return
	}
	ident, message, ok := EchoReply(parsed.Buffer())
	if !ok {
		return
	}
	node.mutex.Lock()
	conn := node.pingers[ident]
	node.mutex.Unlock()
	if conn == nil || parsed.Src.Addr() != conn.destination {
		return
	}
	select {
	case conn.replies <- message:
	default:
	}
	consumed = true
	return
}

func (conn *pingConn) Write(message []byte) (n int, err error) {
	ipPacket, err := EchoPacket(conn.source, conn.destination, message, conn.ident)

	if err != nil {
		return
	}
	err = conn.node.tun.InjectOutbound(ipPacket)

	if err != nil {
		return
	}
	n = len(message)
	return
}

func (conn *pingConn) Read(data []byte) (n int, err error) {
	select {
	case reply := <-conn.replies:
		n = copy(data, reply)
	case <-conn.ctx.Done():
		err = net.ErrClosed
	}
	return
}

func (conn *pingConn) Close() (err error) {
	conn.cancel()
	conn.node.mutex.Lock()
	defer conn.node.mutex.Unlock()
	if conn.node.pingers[conn.ident] == conn {
		delete(conn.node.pingers, conn.ident)
	}
	return
}

func (conn *pingConn) LocalAddr() (addr net.Addr) {
	addr = address{network: "icmp", value: conn.source.String()}
	return
}

func (conn *pingConn) RemoteAddr() (addr net.Addr) {
	addr = address{network: "icmp", value: conn.destination.String()}
	return
}

func (conn *pingConn) SetDeadline(deadline time.Time) (err error) {
	return
}

func (conn *pingConn) SetReadDeadline(deadline time.Time) (err error) {
	return
}

func (conn *pingConn) SetWriteDeadline(deadline time.Time) (err error) {
	return
}

func (addr address) Network() (network string) {
	network = addr.network
	return
}

func (addr address) String() (value string) {
	value = addr.value
	return
}

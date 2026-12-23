package wisp

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/netip"
	"strings"
	"sync"
	"time"
)

// how long a TCP connect may take, as `wasm-vm wisp`'s default
const ConnectTimeout = 10 * time.Second

// New is a server whose streams go to `network`; `send` gets every packet for the client, in
// order (it is called with the server's lock held, so it must not call back into the server).
func New(network Network, send func(packet []byte), logger *slog.Logger) (server *Server) {
	server = &Server{
		mutex:   &sync.Mutex{},
		network: network,
		send:    send,
		logger:  logger,
		streams: map[uint32]*stream{},
	}
	server.ctx, server.cancel = context.WithCancel(context.Background())
	return
}

// Open starts a connection: every stream of the last one is gone, and the handshake goes out
// (INFO with UDP, stream confirmation and wasm-vm's extensions; then the window on stream 0).
func (server *Server) Open() {
	server.Reset()
	server.mutex.Lock()
	defer server.mutex.Unlock()
	extensions := []Extension{
		{ID: UDPExtensionID, Payload: nil},
		{ID: StreamConfirmationExtensionID, Payload: nil},
		{ID: HalfCloseExtensionID, Payload: nil},
		{ID: DownlinkHalfCloseExtensionID, Payload: nil},
		{ID: DownlinkCreditExtensionID, Payload: nil},
	}
	if families := server.network.ICMPFamilies(); families != 0 {
		extensions = append(extensions, Extension{ID: ICMPExtensionID, Payload: []byte{families}})
	}
	server.emit(Info(extensions))
	server.emit(Continue(0, WindowPackets))
}

// Reset ends the connection: every stream is closed, and what the client's INFO said is
// forgotten.
func (server *Server) Reset() {
	server.mutex.Lock()
	defer server.mutex.Unlock()
	server.cancel()
	for _, stream := range server.streams {
		server.finish(stream, 0, false)
	}
	server.ctx, server.cancel = context.WithCancel(context.Background())
	server.halfClose, server.downlinkHalfClose, server.creditWindow, server.icmpFamilies = false, false, 0, 0
	server.sent, server.ahead, server.waiting = 0, 0, nil
}

// emit sends a packet to the client. The lock is held.
func (server *Server) emit(packet []byte) {
	server.sent++
	server.send(packet)
}

// Taken says that the client handled the first `packets` packets since Open. Datagrams are sent
// only so far ahead of it (MaxDatagramsAhead): nothing else bounds what a client that is behind
// has waiting for it.
func (server *Server) Taken(packets uint64) {
	server.mutex.Lock()
	defer server.mutex.Unlock()
	for len(server.waiting) > 0 && server.waiting[0].number <= packets {
		server.ahead -= server.waiting[0].size
		server.waiting = server.waiting[1:]
	}
}

// datagram sends the client a datagram, or drops it if the client is far behind, as a full socket
// buffer would. The lock is held.
func (server *Server) datagram(stream *stream, data []byte) {
	size := len(data) + datagramOverhead
	if server.ahead+size > MaxDatagramsAhead {
		server.counters.Dropped++
		return
	}
	server.counters.BytesDown += uint64(len(data))
	server.emit(Data(stream.id, data))
	server.ahead += size
	server.waiting = append(server.waiting, waiting{number: server.sent, size: size})
}

func (server *Server) Counters() (counters Counters) {
	server.mutex.Lock()
	defer server.mutex.Unlock()
	counters = server.counters
	return
}

// Input takes one packet from the client. An error means it broke the protocol.
func (server *Server) Input(bytes []byte) (err error) {
	packet, err := Decode(bytes)

	if err != nil {
		return
	}
	server.mutex.Lock()
	defer server.mutex.Unlock()
	if packet.Type == InfoPacketType {
		err = server.info(packet)
		return
	}
	if packet.Type == ConnectPacketType {
		server.connect(packet)
		return
	}
	stream := server.streams[packet.StreamID]
	if stream == nil {
		return
	}
	switch packet.Type {
	case DataPacketType:
		server.counters.BytesUp += uint64(len(packet.Data))
		server.data(stream, packet.Data)
	case ShutdownPacketType:
		if stream.kind != TCPStreamType || !server.halfClose || stream.shutdownReceived {
			return
		}
		stream.shutdownReceived = true
		stream.queue <- item{shutdown: true}
	case CreditPacketType:
		if stream.kind != TCPStreamType || server.creditWindow == 0 {
			return
		}
		stream.allowance += int64(packet.Value)
		select {
		case stream.creditChannel <- struct{}{}:
		default:
		}
	case ClosePacketType:
		server.finish(stream, 0, false)
	}
	return
}

// the client's INFO: the extensions it took
func (server *Server) info(packet Packet) (err error) {
	if packet.StreamID != 0 {
		return
	}
	extensions, err := Extensions(packet.Data)

	if err != nil {
		return
	}
	for _, extension := range extensions {
		switch extension.ID {
		case HalfCloseExtensionID:
			server.halfClose = true
		case DownlinkHalfCloseExtensionID:
			server.downlinkHalfClose = true
		case DownlinkCreditExtensionID:
			if len(extension.Payload) >= 4 {
				window := uint32(extension.Payload[0]) | uint32(extension.Payload[1])<<8 | uint32(extension.Payload[2])<<16 | uint32(extension.Payload[3])<<24
				if window >= MinDownlinkWindow {
					server.creditWindow = window
				}
			}
		case ICMPExtensionID:
			server.icmpFamilies = server.network.ICMPFamilies()
		}
	}
	return
}

func (server *Server) connect(packet Packet) {
	if packet.StreamID == 0 || server.streams[packet.StreamID] != nil {
		return
	}
	refuse := func(reason CloseReason) {
		server.counters.Refused++
		server.emit(Close(packet.StreamID, reason))
	}
	if len(server.streams) >= MaxStream {
		refuse(ThrottledCloseReason)
		return
	}
	address, parseErr := netip.ParseAddr(strings.Trim(packet.Host, "[]"))
	if parseErr != nil {
		// the engine sends addresses, never names
		refuse(UnreachableHostCloseReason)
		return
	}
	address = address.Unmap()
	switch packet.StreamType {
	case
		TCPStreamType,
		UDPStreamType:
		if packet.Port == 0 {
			refuse(InvalidInfoCloseReason)
			return
		}
	case ICMPStreamType:
		family := ICMPIPv4
		if address.Is6() {
			family = ICMPIPv6
		}
		if server.icmpFamilies&family == 0 {
			refuse(InvalidInfoCloseReason)
			return
		}
	default:
		refuse(InvalidInfoCloseReason)
		return
	}
	stream := &stream{
		id:            packet.StreamID,
		kind:          packet.StreamType,
		queue:         make(chan item, 2*WindowPackets+1),
		outstanding:   WindowPackets,
		allowance:     int64(server.creditWindow),
		credit:        server.creditWindow > 0 && packet.StreamType == TCPStreamType,
		creditChannel: make(chan struct{}, 1),
	}
	stream.ctx, stream.cancel = context.WithCancel(server.ctx)
	server.streams[stream.id] = stream
	server.counters.Streams++
	server.counters.Active++
	switch stream.kind {
	case TCPStreamType:
		server.counters.TCP++
	case UDPStreamType:
		server.counters.UDP++
	case ICMPStreamType:
		server.counters.ICMP++
	}
	// connector and writer
	go server.run(stream, netip.AddrPortFrom(address, packet.Port))
}

// the client's DATA for the stream's writer
func (server *Server) data(stream *stream, data []byte) {
	if stream.kind == ICMPStreamType && len(data) < echoHeaderLength {
		// no echo request: dropped, as `wasm-vm wisp` does
		return
	}
	if stream.kind != TCPStreamType {
		// datagrams, empty ones too: dropped when the writer is far behind, as a full socket
		// buffer would
		select {
		case stream.queue <- item{data: append([]byte(nil), data...)}:
		default:
		}
		return
	}
	if stream.shutdownReceived {
		return
	}
	if stream.queued >= 2*WindowPackets {
		server.logger.Warn("Client overran its window", "stream", stream.id)
		server.finish(stream, ThrottledCloseReason, true)
		return
	}
	stream.queued++
	if stream.outstanding > 0 {
		stream.outstanding--
	}
	stream.queue <- item{data: append([]byte(nil), data...)}
}

// finish ends the stream, with a CLOSE for the client if `notify`. The lock is held.
func (server *Server) finish(stream *stream, reason CloseReason, notify bool) {
	if stream.closed {
		return
	}
	stream.closed = true
	delete(server.streams, stream.id)
	server.counters.Active--
	if notify {
		server.emit(Close(stream.id, reason))
	}
	stream.cancel()
	if stream.conn != nil {
		if err := stream.conn.Close(); err != nil {
			server.logger.Debug("Could not close connection", "error", err, "stream", stream.id)
		}
	}
}

func (server *Server) fail(stream *stream, reason CloseReason) {
	server.mutex.Lock()
	defer server.mutex.Unlock()
	server.finish(stream, reason, true)
}

// run connects the stream, then writes what the client sends, in order
func (server *Server) run(stream *stream, address netip.AddrPort) {
	var conn net.Conn
	var err error
	switch stream.kind {
	case TCPStreamType:
		ctx, cancel := context.WithTimeout(stream.ctx, ConnectTimeout)
		var tcpConn TCPConn
		tcpConn, err = server.network.DialTCP(ctx, address)
		cancel()
		if err == nil {
			conn = tcpConn
		}
	case UDPStreamType:
		conn, err = server.network.DialUDP(stream.ctx, address)
	case ICMPStreamType:
		conn, err = server.network.DialICMP(stream.ctx, address.Addr())
	}
	if err != nil {
		server.logger.Debug("Could not connect", "error", err, "stream", stream.id, "address", address.String())
		server.mutex.Lock()
		if !stream.closed {
			server.counters.Refused++
		}
		server.mutex.Unlock()
		server.fail(stream, Reason(err))
		return
	}
	server.mutex.Lock()
	if stream.closed {
		server.mutex.Unlock()
		if closeErr := conn.Close(); closeErr != nil {
			server.logger.Debug("Could not close connection", "error", closeErr, "stream", stream.id)
		}
		return
	}
	stream.conn = conn
	if stream.kind == TCPStreamType {
		// stream confirmation, with a fresh window
		stream.outstanding = WindowPackets - min(stream.queued, WindowPackets)
		server.emit(Continue(stream.id, stream.outstanding))
	}
	server.mutex.Unlock()
	// reader
	go server.read(stream, conn)
	for {
		select {
		case <-stream.ctx.Done():
			return
		case next := <-stream.queue:
			if next.shutdown {
				server.shutdown(stream, conn)
				continue
			}
			// an empty TCP packet only counts for the window
			if stream.kind != TCPStreamType || len(next.data) > 0 {
				_, err = conn.Write(next.data)
			}

			if err != nil {
				server.logger.Debug("Could not write", "error", err, "stream", stream.id)
				server.fail(stream, NetworkErrorCloseReason)
				return
			}
			if stream.kind == TCPStreamType {
				server.written(stream)
			}
		}
	}
}

// a DATA packet went out: a new window once the last one is used up and the queue at most half
// full (frame.zig's ServerWindow)
func (server *Server) written(stream *stream) {
	server.mutex.Lock()
	defer server.mutex.Unlock()
	stream.queued--
	if stream.closed || stream.outstanding != 0 || stream.queued > WindowPackets/2 {
		return
	}
	stream.outstanding = WindowPackets - stream.queued
	server.emit(Continue(stream.id, stream.outstanding))
}

// the client's SHUTDOWN, after its last DATA: the FIN; the stream ends if the destination is done
// too
func (server *Server) shutdown(stream *stream, conn net.Conn) {
	err := conn.(TCPConn).CloseWrite()

	if err != nil {
		server.logger.Debug("Could not shut down", "error", err, "stream", stream.id)
	}
	server.mutex.Lock()
	defer server.mutex.Unlock()
	stream.shutdownSent = true
	if stream.shutdownDown {
		server.finish(stream, VoluntaryCloseReason, true)
	}
}

// read sends what the destination sends: TCP within the stream's allowance (downlink credit),
// datagrams unless the client is far behind
func (server *Server) read(stream *stream, conn net.Conn) {
	buffer := make([]byte, MaxData)
	for {
		limit := MaxData
		if stream.credit {
			server.mutex.Lock()
			for stream.allowance <= 0 && !stream.closed {
				server.mutex.Unlock()
				select {
				case <-stream.creditChannel:
				case <-stream.ctx.Done():
					return
				}
				server.mutex.Lock()
			}
			limit = int(min(int64(MaxData), stream.allowance))
			server.mutex.Unlock()
		}
		n, err := conn.Read(buffer[:limit])
		server.mutex.Lock()
		if stream.closed {
			server.mutex.Unlock()
			return
		}
		switch {
		case stream.kind != TCPStreamType:
			// (a datagram may be empty)
			if err == nil {
				server.datagram(stream, buffer[:n])
			}
		case n > 0:
			stream.allowance -= int64(n)
			server.counters.BytesDown += uint64(n)
			server.emit(Data(stream.id, buffer[:n]))
		}
		if err == nil {
			server.mutex.Unlock()
			continue
		}
		switch {
		case stream.kind == TCPStreamType && errors.Is(err, io.EOF) && server.downlinkHalfClose:
			stream.shutdownDown = true
			server.emit(Shutdown(stream.id))
			if stream.shutdownSent {
				server.finish(stream, VoluntaryCloseReason, true)
			}
		case errors.Is(err, io.EOF):
			server.finish(stream, VoluntaryCloseReason, true)
		default:
			server.logger.Debug("Could not read", "error", err, "stream", stream.id)
			server.finish(stream, NetworkErrorCloseReason, true)
		}
		server.mutex.Unlock()
		return
	}
}

// Reason is the CLOSE reason for a failed connect.
func Reason(err error) (reason CloseReason) {
	switch {
	case errors.Is(err, ErrUnreachable):
		reason = UnreachableHostCloseReason
	case errors.Is(err, ErrRefused):
		reason = ConnectionRefusedCloseReason
	case
		errors.Is(err, ErrTimeout),
		errors.Is(err, context.DeadlineExceeded):
		reason = ConnectTimeoutCloseReason
	case errors.Is(err, ErrNotSupported):
		reason = InvalidInfoCloseReason
	default:
		reason = NetworkErrorCloseReason
	}
	return
}

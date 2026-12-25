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

const (
	// how long a TCP connect may take, as `wasm-vm wisp`'s default
	ConnectTimeout = 10 * time.Second
	// A connection into the client's side that has no data yet, either way, ends after this long: it
	// only holds a place. (As `wasm-vm wisp`'s.)
	SilentTimeout = time.Minute
	// how long a connection the client is done with may take none of what is left for it
	DrainTimeout = time.Minute
)

// New is a server whose streams go to `network`; `send` gets every packet for the client, in
// order (it is called with the server's lock held, so it must not call back into the server).
func New(network Network, send func(packet []byte), logger *slog.Logger) (server *Server) {
	server = &Server{
		mutex:       &sync.Mutex{},
		network:     network,
		send:        send,
		logger:      logger,
		streams:     map[uint32]*stream{},
		listening:   map[uint16]func(){},
		nextInbound: FirstInboundID,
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
		{ID: PublishExtensionID, Payload: nil},
	}
	if families := server.network.ICMPFamilies(); families != 0 {
		extensions = append(extensions, Extension{ID: ICMPExtensionID, Payload: []byte{families}})
	}
	server.emit(Info(extensions))
	server.emit(Continue(0, WindowPackets))
}

// Reset ends the connection: every stream is closed, no port is listened on, and what the client's
// INFO said is forgotten.
func (server *Server) Reset() {
	server.mutex.Lock()
	defer server.mutex.Unlock()
	server.cancel()
	for _, stream := range server.streams {
		server.finish(stream, 0, false)
	}
	for port, stop := range server.listening {
		delete(server.listening, port)
		stop()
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
	if packet.Type == ListenPacketType {
		server.listen(packet.Port)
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
	case ContinuePacketType:
		// the guest took the connection: it gets what the peer sends, this far ahead of its CREDITs
		if !stream.inbound || stream.accepted {
			return
		}
		stream.accepted = true
		stream.allowance = int64(packet.Value)
		// reader
		go server.read(stream, stream.conn)
	case ShutdownPacketType:
		if stream.kind != TCPStreamType || !(server.halfClose || stream.inbound) || stream.shutdownReceived {
			return
		}
		stream.shutdownReceived = true
		stream.queue <- item{shutdown: true}
	case CreditPacketType:
		if !stream.credit {
			return
		}
		stream.allowance += int64(packet.Value)
		select {
		case stream.creditChannel <- struct{}{}:
		default:
		}
	case ClosePacketType:
		if packet.Reason == VoluntaryCloseReason && stream.conn != nil && stream.kind == TCPStreamType {
			server.drain(stream)
			return
		}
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
		window:        WindowPackets,
		queue:         make(chan item, 2*WindowPackets+2),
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

// listen gets the client the connections that come in on a port of the network's end. The lock is
// held.
func (server *Server) listen(port uint16) {
	// (Not `emit`: the page takes these two kinds of packets out, the engine never counts them.)
	if port == 0 || (server.listening[port] == nil && len(server.listening) >= MaxPorts) {
		server.send(Listening(port, BlockedCloseReason, ""))
		return
	}
	if server.listening[port] != nil {
		return
	}
	ctx := server.ctx
	where, stop, err := server.network.Listen(port, func(from string) (take func(conn TCPConn)) {
		server.mutex.Lock()
		defer server.mutex.Unlock()
		if ctx.Err() != nil || server.inbound >= MaxInbound {
			server.counters.Refused++
			return
		}
		take = func(conn TCPConn) {
			server.accept(ctx, port, from, conn)
		}
		return
	})

	if err != nil {
		server.logger.Warn("Could not listen", "error", err, "port", port)
		server.send(Listening(port, ListenFailedCloseReason, ""))
		return
	}
	server.listening[port] = stop
	server.send(Listening(port, Listens, where))
}

// accept makes a connection that came in a stream into the client's side. Nothing is read from it
// before the client's CONTINUE says that the guest took it. `ctx`: the server's connection that the
// port was asked for on.
func (server *Server) accept(ctx context.Context, port uint16, from string, conn TCPConn) {
	server.mutex.Lock()
	defer server.mutex.Unlock()
	if ctx.Err() != nil || server.inbound >= MaxInbound {
		if err := conn.Close(); err != nil {
			server.logger.Debug("Could not close connection", "error", err, "port", port)
		}
		return
	}
	for server.streams[server.nextInbound] != nil {
		server.nextInbound = nextInbound(server.nextInbound)
	}
	stream := &stream{
		id:            server.nextInbound,
		kind:          TCPStreamType,
		conn:          conn,
		queue:         make(chan item, 2*InboundPackets+2),
		window:        InboundPackets,
		outstanding:   InboundPackets,
		credit:        true,
		creditChannel: make(chan struct{}, 1),
		inbound:       true,
	}
	server.nextInbound = nextInbound(server.nextInbound)
	stream.ctx, stream.cancel = context.WithCancel(ctx)
	server.streams[stream.id] = stream
	server.inbound++
	server.counters.Streams++
	server.counters.Active++
	server.counters.TCP++
	server.send(Accept(stream.id, port, stream.window, from))
	// writer
	go server.write(stream, conn)
	silence := time.AfterFunc(SilentTimeout, func() {
		server.mutex.Lock()
		defer server.mutex.Unlock()
		if !stream.active {
			server.finish(stream, DataTimeoutCloseReason, true)
		}
	})
	context.AfterFunc(stream.ctx, func() {
		silence.Stop()
	})
}

func nextInbound(id uint32) (next uint32) {
	next = id + 1
	if next >= EndInboundID {
		next = FirstInboundID
	}
	return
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
	if stream.queued >= 2*stream.window {
		server.logger.Warn("Client overran its window", "stream", stream.id)
		server.finish(stream, ThrottledCloseReason, true)
		return
	}
	stream.active = true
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
	if stream.inbound {
		server.inbound--
	}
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

// drain ends a TCP stream the client is done with: what it sent before still goes out, as long as
// the peer takes it (and holds its place among those that came in until then). The lock is held.
func (server *Server) drain(stream *stream) {
	if stream.queued == 0 && (!stream.shutdownReceived || stream.shutdownSent) {
		server.finish(stream, 0, false)
		return
	}
	stream.closed = true
	delete(server.streams, stream.id)
	server.counters.Active--
	stream.draining = true
	server.extend(stream)
	stream.queue <- item{last: true}
}

// extend gives the peer DrainTimeout more to take something.
func (server *Server) extend(stream *stream) {
	if err := stream.conn.SetWriteDeadline(time.Now().Add(DrainTimeout)); err != nil {
		server.logger.Debug("Could not set a deadline", "error", err, "stream", stream.id)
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
	server.write(stream, conn)
}

// write sends what the client sends, in order, until the stream ends
func (server *Server) write(stream *stream, conn net.Conn) {
	defer stream.cancel()
	defer func() {
		if closeErr := conn.Close(); closeErr != nil {
			server.logger.Debug("Could not close connection", "error", closeErr, "stream", stream.id)
		}
		server.mutex.Lock()
		defer server.mutex.Unlock()
		if stream.draining && stream.inbound {
			server.inbound--
		}
	}()
	for {
		select {
		case <-stream.ctx.Done():
			return
		case next := <-stream.queue:
			if next.last {
				return
			}
			if next.shutdown {
				server.shutdown(stream, conn)
				continue
			}
			// an empty TCP packet only counts for the window
			var err error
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
	if stream.closed {
		server.extend(stream)
		return
	}
	if stream.outstanding != 0 || stream.queued > stream.window/2 {
		return
	}
	stream.outstanding = stream.window - stream.queued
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
			stream.active = true
			stream.allowance -= int64(n)
			server.counters.BytesDown += uint64(n)
			server.emit(Data(stream.id, buffer[:n]))
		}
		if err == nil {
			server.mutex.Unlock()
			continue
		}
		switch {
		case stream.kind == TCPStreamType && errors.Is(err, io.EOF) && (server.downlinkHalfClose || stream.inbound):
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

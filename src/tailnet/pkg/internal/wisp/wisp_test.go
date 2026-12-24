//go:build unit

package wisp_test

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/netip"
	"reflect"
	"sync"
	"syscall"
	"testing"
	"testing/synctest"
	"time"

	"github.com/Rasek91/wasm-vm/src/tailnet/pkg/internal/wisp"
)

// loopback is a wisp.Network on 127.0.0.1: TEST-NET-1 (192.0.2.0/24) has no route, port 9 is a
// connection that never takes what it is sent, and ICMP echo is answered in memory.
type loopback struct{}

type stuckConn struct {
	net.Conn
	done  chan struct{}
	close func()
}

func newStuckConn() (conn stuckConn) {
	done := make(chan struct{})
	// (the server's writer and its lock's holder may both close it, as they may a real one)
	conn = stuckConn{Conn: nil, done: done, close: sync.OnceFunc(func() {
		close(done)
	})}
	return
}

func (conn stuckConn) Write(data []byte) (n int, err error) {
	<-conn.done
	err = net.ErrClosed
	return
}

func (conn stuckConn) Read(data []byte) (n int, err error) {
	<-conn.done
	err = net.ErrClosed
	return
}

func (conn stuckConn) Close() (err error) {
	conn.close()
	return
}

func (conn stuckConn) CloseWrite() (err error) {
	return
}

// echoConn answers each echo request with its reply.
type echoConn struct {
	net.Conn
	replies chan []byte
	done    chan struct{}
}

func (conn *echoConn) Write(data []byte) (n int, err error) {
	reply := append([]byte(nil), data...)
	reply[0] = 0
	select {
	case conn.replies <- reply:
	case <-conn.done:
		err = net.ErrClosed
		return
	}
	n = len(data)
	return
}

func (conn *echoConn) Read(data []byte) (n int, err error) {
	select {
	case reply := <-conn.replies:
		n = copy(data, reply)
	case <-conn.done:
		err = net.ErrClosed
	}
	return
}

func (conn *echoConn) Close() (err error) {
	select {
	case <-conn.done:
	default:
		close(conn.done)
	}
	return
}

func unreachable(address netip.Addr) (isUnreachable bool) {
	isUnreachable = netip.MustParsePrefix("192.0.2.0/24").Contains(address)
	return
}

func (network loopback) DialTCP(ctx context.Context, address netip.AddrPort) (conn wisp.TCPConn, err error) {
	if unreachable(address.Addr()) {
		err = wisp.ErrUnreachable
		return
	}
	if address.Port() == 9 {
		conn = newStuckConn()
		return
	}
	dialer := net.Dialer{}
	netConn, dialErr := dialer.DialContext(ctx, "tcp", address.String())

	if err = dialErr; err != nil {
		if errors.Is(err, syscall.ECONNREFUSED) {
			err = fmt.Errorf("%w: %w", wisp.ErrRefused, err)
		}
		return
	}
	conn = netConn.(*net.TCPConn)
	return
}

func (network loopback) DialUDP(ctx context.Context, address netip.AddrPort) (conn net.Conn, err error) {
	if unreachable(address.Addr()) {
		err = wisp.ErrUnreachable
		return
	}
	dialer := net.Dialer{}
	conn, err = dialer.DialContext(ctx, "udp", address.String())
	return
}

func (network loopback) DialICMP(ctx context.Context, address netip.Addr) (conn net.Conn, err error) {
	conn = &echoConn{Conn: nil, replies: make(chan []byte, 8), done: make(chan struct{})}
	return
}

func (network loopback) ICMPFamilies() (families byte) {
	families = wisp.ICMPIPv4 | wisp.ICMPIPv6
	return
}

func (network loopback) Listen(port uint16, incoming wisp.Incoming) (where string, stop func(), err error) {
	err = errors.New("nobody connects to this network")
	return
}

// doors is a loopback whose ports the test connects to itself (connect); port 9 can't be had.
type doors struct {
	loopback
	mutex    *sync.Mutex
	incoming map[uint16]wisp.Incoming
}

func newDoors() (network doors) {
	network = doors{mutex: &sync.Mutex{}, incoming: map[uint16]wisp.Incoming{}}
	return
}

func (network doors) Listen(port uint16, incoming wisp.Incoming) (where string, stop func(), err error) {
	if port == 9 {
		err = errors.New("in use")
		return
	}
	network.mutex.Lock()
	defer network.mutex.Unlock()
	network.incoming[port] = incoming
	where = fmt.Sprintf("here:%d", port)
	stop = func() {
		network.mutex.Lock()
		defer network.mutex.Unlock()
		delete(network.incoming, port)
	}
	return
}

// door asks to come in on a port: nil if nobody listens there, or it is refused.
func (network doors) door(port uint16) (take func(conn wisp.TCPConn)) {
	network.mutex.Lock()
	incoming := network.incoming[port]
	network.mutex.Unlock()
	if incoming != nil {
		take = incoming("100.64.0.9:50000 (laptop)")
	}
	return
}

// connect comes in on a port over a real socket pair: the peer's end.
func (network doors) connect(state *testing.T, port uint16) (peer *net.TCPConn) {
	take := network.door(port)
	if take == nil {
		state.Fatalf("Port %d refuses the connection", port)
	}
	listener, err := net.ListenTCP("tcp", net.TCPAddrFromAddrPort(netip.MustParseAddrPort("127.0.0.1:0")))

	if err != nil {
		state.Fatalf("Cannot listen, error: %s", err.Error())
	}
	defer func() {
		_ = listener.Close()
	}()
	peer, err = net.DialTCP("tcp", nil, listener.Addr().(*net.TCPAddr))

	if err != nil {
		state.Fatalf("Cannot connect, error: %s", err.Error())
	}
	state.Cleanup(func() {
		_ = peer.Close()
	})
	conn, err := listener.AcceptTCP()

	if err != nil {
		state.Fatalf("Cannot accept, error: %s", err.Error())
	}
	take(conn)
	return
}

// client is the engine's end: the packets the server sends, in order.
type client struct {
	server  *wisp.Server
	packets chan wisp.Packet
}

func newClient() (testClient client) {
	testClient = newClientOn(loopback{})
	return
}

func newClientOn(network wisp.Network) (testClient client) {
	packets := make(chan wisp.Packet, 4096)
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	testClient = client{
		server: wisp.New(network, func(packet []byte) {
			decoded, err := wisp.Decode(append([]byte(nil), packet...))
			if err != nil {
				panic(err)
			}
			packets <- decoded
		}, logger),
		packets: packets,
	}
	return
}

// open does the handshake, the client taking the extensions in `extensions`.
func (testClient client) open(extensions []wisp.Extension) (err error) {
	testClient.server.Open()
	info, err := testClient.next()

	if err != nil {
		return
	}
	if info.Type != wisp.InfoPacketType || info.Major != 2 {
		err = fmt.Errorf("first packet was not a v2 INFO instead: %+v", info)
		return
	}
	window, err := testClient.next()

	if err != nil {
		return
	}
	if window.Type != wisp.ContinuePacketType || window.StreamID != 0 || window.Value != wisp.WindowPackets {
		err = fmt.Errorf("second packet was not CONTINUE %d on stream 0 instead: %+v", wisp.WindowPackets, window)
		return
	}
	err = testClient.server.Input(wisp.Info(extensions))
	return
}

func (testClient client) next() (packet wisp.Packet, err error) {
	select {
	case packet = <-testClient.packets:
	case <-time.After(5 * time.Second):
		err = errors.New("no packet within 5 s")
	}
	return
}

// expect reads the next packet and checks its type and stream.
func (testClient client) expect(packetType wisp.PacketType, streamID uint32) (packet wisp.Packet, err error) {
	packet, err = testClient.next()

	if err != nil {
		return
	}
	if packet.Type != packetType || packet.StreamID != streamID {
		err = fmt.Errorf("packet was not type %#x on stream %d instead: %+v", packetType, streamID, packet)
	}
	return
}

// quiet checks that nothing arrives for a while.
func (testClient client) quiet() (err error) {
	select {
	case packet := <-testClient.packets:
		err = fmt.Errorf("unexpected packet: %+v", packet)
	case <-time.After(200 * time.Millisecond):
	}
	return
}

func creditExtension(window uint32) (extension wisp.Extension) {
	extension = wisp.Extension{ID: wisp.DownlinkCreditExtensionID, Payload: binary.LittleEndian.AppendUint32(nil, window)}
	return
}

var allExtensions = []wisp.Extension{
	{ID: wisp.UDPExtensionID, Payload: nil},
	{ID: wisp.StreamConfirmationExtensionID, Payload: nil},
	{ID: wisp.HalfCloseExtensionID, Payload: nil},
	{ID: wisp.ICMPExtensionID, Payload: nil},
	{ID: wisp.DownlinkHalfCloseExtensionID, Payload: nil},
	creditExtension(wisp.MinDownlinkWindow),
}

// listen starts a TCP server on 127.0.0.1 that runs `serve` for its one connection.
func listen(state *testing.T, serve func(conn *net.TCPConn) (err error)) (address netip.AddrPort) {
	listener, err := net.ListenTCP("tcp", net.TCPAddrFromAddrPort(netip.MustParseAddrPort("127.0.0.1:0")))

	if err != nil {
		state.Fatalf("Cannot listen, error: %s", err.Error())
	}
	state.Cleanup(func() {
		if closeErr := listener.Close(); closeErr != nil && !errors.Is(closeErr, net.ErrClosed) {
			state.Errorf("Cannot close listener, error: %s", closeErr.Error())
		}
	})
	go func() {
		conn, acceptErr := listener.AcceptTCP()
		if acceptErr != nil {
			return
		}
		if serveErr := serve(conn); serveErr != nil {
			state.Errorf("Test server failed, error: %s", serveErr.Error())
		}
		if closeErr := conn.Close(); closeErr != nil {
			state.Errorf("Cannot close test connection, error: %s", closeErr.Error())
		}
	}()
	address = listener.Addr().(*net.TCPAddr).AddrPort()
	return
}

// Test if wisp.Decode returns with the expected output.
func TestDecodePositive(state *testing.T) {
	type testCase struct {
		Bytes    []byte
		Expected wisp.Packet
	}
	positiveCases := []testCase{
		{Bytes: wisp.Connect(1, wisp.TCPStreamType, "100.64.0.1", 80), Expected: wisp.Packet{Type: wisp.ConnectPacketType, StreamID: 1, StreamType: wisp.TCPStreamType, Port: 80, Host: "100.64.0.1"}},
		{Bytes: wisp.Data(7, []byte("hi")), Expected: wisp.Packet{Type: wisp.DataPacketType, StreamID: 7, Data: []byte("hi")}},
		{Bytes: wisp.Continue(0, 128), Expected: wisp.Packet{Type: wisp.ContinuePacketType, StreamID: 0, Value: 128}},
		{Bytes: wisp.Credit(9, 0x10000), Expected: wisp.Packet{Type: wisp.CreditPacketType, StreamID: 9, Value: 0x10000}},
		{Bytes: wisp.Close(9, wisp.ThrottledCloseReason), Expected: wisp.Packet{Type: wisp.ClosePacketType, StreamID: 9, Reason: wisp.ThrottledCloseReason}},
		{Bytes: wisp.Listen(2222), Expected: wisp.Packet{Type: wisp.ListenPacketType, Port: 2222}},
		{Bytes: wisp.Listening(22, wisp.Listens, "[fd7a::1]:22"), Expected: wisp.Packet{Type: wisp.ListeningPacketType, Port: 22, Reason: wisp.Listens, Text: "[fd7a::1]:22"}},
		{Bytes: wisp.Accept(0x80000001, 22, 16, "100.64.0.9:1"), Expected: wisp.Packet{Type: wisp.AcceptPacketType, StreamID: 0x80000001, Port: 22, Value: 16, Text: "100.64.0.9:1"}},
		{Bytes: wisp.Shutdown(7), Expected: wisp.Packet{Type: wisp.ShutdownPacketType, StreamID: 7}},
		{Bytes: wisp.Info([]wisp.Extension{{ID: wisp.UDPExtensionID, Payload: nil}}), Expected: wisp.Packet{Type: wisp.InfoPacketType, Major: 2, Data: []byte{1, 0, 0, 0, 0}}},
	}
	for _, positive := range positiveCases {
		packet, err := wisp.Decode(positive.Bytes)

		if err != nil {
			state.Errorf("Test of wisp.Decode failed, error: %s", err.Error())
			continue
		}
		if !reflect.DeepEqual(packet, positive.Expected) {
			state.Errorf("wisp.Decode(%x) return value was not %+v instead: %+v", positive.Bytes, positive.Expected, packet)
		}
	}
	// the same bytes as frame.zig's round trip
	if !bytes.Equal(wisp.Connect(1, wisp.TCPStreamType, "example.com", 80), []byte("\x01\x01\x00\x00\x00\x01\x50\x00example.com")) {
		state.Errorf("Test of wisp.Connect failed, bytes differ from frame.zig's")
	}
	extensions, err := wisp.Extensions([]byte("\x01\x00\x00\x00\x00\x04\x02\x00\x00\x00hi"))

	if err != nil || len(extensions) != 2 || extensions[1].ID != 0x04 || string(extensions[1].Payload) != "hi" {
		state.Errorf("Test of wisp.Extensions failed, extensions: %+v, error: %v", extensions, err)
	}
}

// Test if wisp.Decode returns with the expected errors.
func TestDecodeNegative(state *testing.T) {
	type testCase struct {
		Bytes    []byte
		Expected error
	}
	negativeCases := []testCase{
		{Bytes: []byte{}, Expected: wisp.ErrTruncated},
		{Bytes: []byte("\x02\x01\x00\x00"), Expected: wisp.ErrTruncated},
		{Bytes: []byte("\x01\x01\x00\x00\x00\x01\x50"), Expected: wisp.ErrTruncated},
		{Bytes: []byte("\x03\x01\x00\x00\x00\x01\x00\x00"), Expected: wisp.ErrTruncated},
		{Bytes: []byte("\x04\x01\x00\x00\x00"), Expected: wisp.ErrTruncated},
		{Bytes: []byte("\x05\x00\x00\x00\x00\x02"), Expected: wisp.ErrTruncated},
		{Bytes: []byte("\xe5\x00\x00\x00\x00\x16"), Expected: wisp.ErrTruncated},
		{Bytes: []byte("\xe6\x00\x00\x00\x00\x16\x00"), Expected: wisp.ErrTruncated},
		{Bytes: []byte("\xe7\x00\x00\x00\x80\x16\x00\x10\x00\x00"), Expected: wisp.ErrTruncated},
		{Bytes: []byte("\x00\x01\x00\x00\x00"), Expected: wisp.ErrUnknownType},
		{Bytes: []byte("\xe2\x01\x00\x00\x00\x03"), Expected: wisp.ErrUnknownType},
	}
	for _, negative := range negativeCases {
		_, err := wisp.Decode(negative.Bytes)

		if !errors.Is(err, negative.Expected) {
			state.Errorf("wisp.Decode(%x) return value was not %v instead: %v", negative.Bytes, negative.Expected, err)
		}
	}
	for _, records := range [][]byte{[]byte("\x01\x00\x00"), []byte("\x01\x05\x00\x00\x00ab")} {
		_, err := wisp.Extensions(records)

		if !errors.Is(err, wisp.ErrTruncated) {
			state.Errorf("wisp.Extensions(%x) return value was not %v instead: %v", records, wisp.ErrTruncated, err)
		}
	}
}

// Test if wisp.Server.Open returns with the expected output.
func TestOpenPositive(state *testing.T) {
	testClient := newClient()
	testClient.server.Open()
	info, err := testClient.expect(wisp.InfoPacketType, 0)

	if err != nil {
		state.Fatalf("Test of wisp.Server.Open failed, error: %s", err.Error())
	}
	extensions, err := wisp.Extensions(info.Data)

	if err != nil {
		state.Fatalf("Test of wisp.Server.Open failed, error: %s", err.Error())
	}
	expected := []wisp.Extension{
		{ID: wisp.UDPExtensionID, Payload: []byte{}},
		{ID: wisp.StreamConfirmationExtensionID, Payload: []byte{}},
		{ID: wisp.HalfCloseExtensionID, Payload: []byte{}},
		{ID: wisp.DownlinkHalfCloseExtensionID, Payload: []byte{}},
		{ID: wisp.DownlinkCreditExtensionID, Payload: []byte{}},
		{ID: wisp.PublishExtensionID, Payload: []byte{}},
		{ID: wisp.ICMPExtensionID, Payload: []byte{wisp.ICMPIPv4 | wisp.ICMPIPv6}},
	}
	if !reflect.DeepEqual(extensions, expected) {
		state.Errorf("Test of wisp.Server.Open failed, extensions should be %+v, extensions: %+v", expected, extensions)
	}
	window, err := testClient.expect(wisp.ContinuePacketType, 0)

	if err != nil || window.Value != wisp.WindowPackets {
		state.Errorf("Test of wisp.Server.Open failed, window: %+v, error: %v", window, err)
	}
}

// Test if wisp.Server.Input returns with the expected output: a TCP stream with both
// half-closes.
func TestInputTCPPositive(state *testing.T) {
	address := listen(state, func(conn *net.TCPConn) (err error) {
		request, err := io.ReadAll(conn)

		if err != nil {
			return
		}
		_, err = conn.Write(append([]byte("got:"), request...))

		if err != nil {
			return
		}
		err = conn.CloseWrite()

		if err != nil {
			return
		}
		// the server's end stays open until the client closes the stream
		_, err = io.ReadAll(conn)
		return
	})
	testClient := newClient()
	err := testClient.open(allExtensions)

	if err != nil {
		state.Fatalf("Test of wisp.Server.Input failed, error: %s", err.Error())
	}
	steps := []func() (err error){
		func() (err error) {
			err = testClient.server.Input(wisp.Connect(1, wisp.TCPStreamType, address.Addr().String(), address.Port()))
			return
		},
		func() (err error) {
			confirm, err := testClient.expect(wisp.ContinuePacketType, 1)
			if err == nil && confirm.Value != wisp.WindowPackets {
				err = fmt.Errorf("confirmation return value was not %d instead: %d", wisp.WindowPackets, confirm.Value)
			}
			return
		},
		func() (err error) {
			err = testClient.server.Input(wisp.Data(1, []byte("hello")))
			if err == nil {
				err = testClient.server.Input(wisp.Shutdown(1))
			}
			return
		},
		func() (err error) {
			var received []byte
			for len(received) < len("got:hello") {
				data, dataErr := testClient.expect(wisp.DataPacketType, 1)
				if err = dataErr; err != nil {
					return
				}
				received = append(received, data.Data...)
			}
			if string(received) != "got:hello" {
				err = fmt.Errorf("data return value was not got:hello instead: %q", received)
			}
			return
		},
		func() (err error) {
			_, err = testClient.expect(wisp.ShutdownPacketType, 1)
			return
		},
		func() (err error) {
			closePacket, err := testClient.expect(wisp.ClosePacketType, 1)
			if err == nil && closePacket.Reason != wisp.VoluntaryCloseReason {
				err = fmt.Errorf("close reason was not %#x instead: %#x", wisp.VoluntaryCloseReason, closePacket.Reason)
			}
			return
		},
	}
	for index, step := range steps {
		err = step()

		if err != nil {
			state.Errorf("Test of wisp.Server.Input failed at step %d, error: %s", index, err.Error())
			return
		}
	}
	counters := testClient.server.Counters()
	if counters.TCP != 1 || counters.Active != 0 || counters.BytesUp != 5 || counters.BytesDown != 9 {
		state.Errorf("Test of wisp.Server.Input failed, counters: %+v", counters)
	}
}

// Test if wisp.Server.Input returns with the expected output: the downlink stays within the
// client's credit.
func TestInputCreditPositive(state *testing.T) {
	const size = 200 << 10
	address := listen(state, func(conn *net.TCPConn) (err error) {
		_, err = conn.Write(bytes.Repeat([]byte{'x'}, size))
		return
	})
	testClient := newClient()
	err := testClient.open(allExtensions)

	if err != nil {
		state.Fatalf("Test of wisp.Server.Input failed, error: %s", err.Error())
	}
	err = testClient.server.Input(wisp.Connect(1, wisp.TCPStreamType, address.Addr().String(), address.Port()))

	if err != nil {
		state.Fatalf("Test of wisp.Server.Input failed, error: %s", err.Error())
	}
	_, err = testClient.expect(wisp.ContinuePacketType, 1)

	if err != nil {
		state.Fatalf("Test of wisp.Server.Input failed, error: %s", err.Error())
	}
	received := 0
	// receive until quiet: at most the window
	collect := func() (closed bool) {
		for {
			select {
			case packet := <-testClient.packets:
				switch packet.Type {
				case wisp.DataPacketType:
					received += len(packet.Data)
				case wisp.ShutdownPacketType:
					closed = true
					return
				}
			case <-time.After(300 * time.Millisecond):
				return
			}
		}
	}
	collect()
	if received != wisp.MinDownlinkWindow {
		state.Errorf("Test of wisp.Server.Input failed, received should be %d, received: %d", wisp.MinDownlinkWindow, received)
		return
	}
	for range 4 {
		err = testClient.server.Input(wisp.Credit(1, wisp.MinDownlinkWindow))

		if err != nil {
			state.Fatalf("Test of wisp.Server.Input failed, error: %s", err.Error())
		}
		if collect() {
			break
		}
	}
	if received != size {
		state.Errorf("Test of wisp.Server.Input failed, received should be %d, received: %d", size, received)
	}
}

// Test if wisp.Server.Input returns with the expected output: UDP and ICMP streams.
func TestInputDatagramPositive(state *testing.T) {
	udpConn, err := net.ListenUDP("udp", net.UDPAddrFromAddrPort(netip.MustParseAddrPort("127.0.0.1:0")))

	if err != nil {
		state.Fatalf("Test of wisp.Server.Input failed, cannot listen, error: %s", err.Error())
	}
	defer func() {
		if closeErr := udpConn.Close(); closeErr != nil {
			state.Errorf("Test of wisp.Server.Input failed, cannot close, error: %s", closeErr.Error())
		}
	}()
	// UDP echo
	go func() {
		buffer := make([]byte, 2048)
		for {
			n, from, readErr := udpConn.ReadFromUDPAddrPort(buffer)
			if readErr != nil {
				return
			}
			if _, writeErr := udpConn.WriteToUDPAddrPort(buffer[:n], from); writeErr != nil {
				return
			}
		}
	}()
	testClient := newClient()
	err = testClient.open(allExtensions)

	if err != nil {
		state.Fatalf("Test of wisp.Server.Input failed, error: %s", err.Error())
	}
	address := udpConn.LocalAddr().(*net.UDPAddr).AddrPort()
	echoRequest := []byte{8, 0, 0, 0, 0x12, 0x34, 0, 1, 'a', 'b'}
	positiveCases := []struct {
		Connect  []byte
		Data     []byte
		Expected []byte
	}{
		{Connect: wisp.Connect(1, wisp.UDPStreamType, address.Addr().String(), address.Port()), Data: []byte("ping"), Expected: []byte("ping")},
		{Connect: wisp.Connect(2, wisp.ICMPStreamType, "100.64.0.1", 0), Data: echoRequest, Expected: append([]byte{0}, echoRequest[1:]...)},
	}
	for index, positive := range positiveCases {
		id := uint32(index + 1)
		err = testClient.server.Input(positive.Connect)

		if err == nil {
			err = testClient.server.Input(wisp.Data(id, positive.Data))
		}
		if err != nil {
			state.Errorf("Test of wisp.Server.Input failed, error: %s", err.Error())
			continue
		}
		reply, replyErr := testClient.expect(wisp.DataPacketType, id)
		if replyErr != nil {
			state.Errorf("Test of wisp.Server.Input failed, error: %s", replyErr.Error())
			continue
		}
		if !bytes.Equal(reply.Data, positive.Expected) {
			state.Errorf("Test of wisp.Server.Input failed, reply should be %x, reply: %x", positive.Expected, reply.Data)
		}
	}
	// the client closes: no answer
	err = testClient.server.Input(wisp.Close(1, wisp.VoluntaryCloseReason))

	if err != nil {
		state.Errorf("Test of wisp.Server.Input failed, error: %s", err.Error())
	}
	if err = testClient.quiet(); err != nil {
		state.Errorf("Test of wisp.Server.Input failed, error: %s", err.Error())
	}
	if counters := testClient.server.Counters(); counters.Active != 1 || counters.UDP != 1 || counters.ICMP != 1 {
		state.Errorf("Test of wisp.Server.Input failed, counters: %+v", counters)
	}
}

// Test if wisp.Server.Input returns with the expected output: empty DATA packets. On UDP each is a
// datagram, both ways; on ICMP it is dropped; on TCP it is no FIN, but counts for the window.
func TestInputEmptyPositive(state *testing.T) {
	udpConn, err := net.ListenUDP("udp", net.UDPAddrFromAddrPort(netip.MustParseAddrPort("127.0.0.1:0")))

	if err != nil {
		state.Fatalf("Test of wisp.Server.Input failed, cannot listen, error: %s", err.Error())
	}
	defer func() {
		if closeErr := udpConn.Close(); closeErr != nil {
			state.Errorf("Test of wisp.Server.Input failed, cannot close, error: %s", closeErr.Error())
		}
	}()
	// UDP echo, and the lengths that reached it
	lengths := make(chan int, 8)
	go func() {
		buffer := make([]byte, 2048)
		for {
			n, from, readErr := udpConn.ReadFromUDPAddrPort(buffer)
			if readErr != nil {
				return
			}
			lengths <- n
			if _, writeErr := udpConn.WriteToUDPAddrPort(buffer[:n], from); writeErr != nil {
				return
			}
		}
	}()
	tcpAddress := listen(state, func(conn *net.TCPConn) (err error) {
		request, err := io.ReadAll(conn)

		if err != nil {
			return
		}
		_, err = conn.Write(append([]byte("got:"), request...))
		return
	})
	testClient := newClient()
	err = testClient.open(allExtensions)

	if err != nil {
		state.Fatalf("Test of wisp.Server.Input failed, error: %s", err.Error())
	}
	// input sends the packets, in order
	input := func(packets ...[]byte) {
		state.Helper()
		for _, packet := range packets {
			if inputErr := testClient.server.Input(packet); inputErr != nil {
				state.Fatalf("Test of wisp.Server.Input failed, error: %s", inputErr.Error())
			}
		}
	}
	// expectData reads the stream's next packet: DATA with `expected`
	expectData := func(streamID uint32, expected []byte) {
		state.Helper()
		packet, dataErr := testClient.expect(wisp.DataPacketType, streamID)
		if dataErr != nil {
			state.Fatalf("Test of wisp.Server.Input failed, error: %s", dataErr.Error())
		}
		if !bytes.Equal(packet.Data, expected) {
			state.Errorf("Test of wisp.Server.Input failed, data should be %q, data: %q", expected, packet.Data)
		}
	}
	udpAddress := udpConn.LocalAddr().(*net.UDPAddr).AddrPort()
	input(wisp.Connect(1, wisp.UDPStreamType, udpAddress.Addr().String(), udpAddress.Port()), wisp.Data(1, nil), wisp.Data(1, []byte("after")))
	for _, expected := range [][]byte{{}, []byte("after")} {
		expectData(1, expected)
		if length := <-lengths; length != len(expected) {
			state.Errorf("Test of wisp.Server.Input failed, datagram length should be %d, length: %d", len(expected), length)
		}
	}
	echoRequest := []byte{8, 0, 0, 0, 0x12, 0x34, 0, 1, 'a', 'b'}
	input(wisp.Connect(2, wisp.ICMPStreamType, "100.64.0.1", 0), wisp.Data(2, nil), wisp.Data(2, echoRequest[:7]), wisp.Data(2, echoRequest))
	expectData(2, append([]byte{0}, echoRequest[1:]...))
	input(wisp.Connect(3, wisp.TCPStreamType, tcpAddress.Addr().String(), tcpAddress.Port()))
	for range 2 {
		// the confirmation, then the new window once the empty packets used up the first
		window, windowErr := testClient.expect(wisp.ContinuePacketType, 3)
		if windowErr != nil {
			state.Fatalf("Test of wisp.Server.Input failed, error: %s", windowErr.Error())
		}
		if window.Value < wisp.WindowPackets/2 {
			state.Errorf("Test of wisp.Server.Input failed, window should be at least %d, window: %d", wisp.WindowPackets/2, window.Value)
		}
		for range window.Value {
			input(wisp.Data(3, nil))
		}
	}
	_, err = testClient.expect(wisp.ContinuePacketType, 3)

	if err != nil {
		state.Fatalf("Test of wisp.Server.Input failed, error: %s", err.Error())
	}
	// no FIN reached the destination yet: it would have answered and closed
	if err = testClient.quiet(); err != nil {
		state.Errorf("Test of wisp.Server.Input failed, error: %s", err.Error())
	}
	input(wisp.Data(3, []byte("hello")), wisp.Data(3, nil), wisp.Shutdown(3))
	expectData(3, []byte("got:hello"))
}

// Test if wisp.Server.Input returns with the expected output: UDP and ICMP streams have no credit.
// Several of the client's windows go through each, every datagram whole.
func TestInputDatagramCreditPositive(state *testing.T) {
	udpConn, err := net.ListenUDP("udp", net.UDPAddrFromAddrPort(netip.MustParseAddrPort("127.0.0.1:0")))

	if err != nil {
		state.Fatalf("Test of wisp.Server.Input failed, cannot listen, error: %s", err.Error())
	}
	defer func() {
		if closeErr := udpConn.Close(); closeErr != nil {
			state.Errorf("Test of wisp.Server.Input failed, cannot close, error: %s", closeErr.Error())
		}
	}()
	// UDP echo
	go func() {
		buffer := make([]byte, 65536)
		for {
			n, from, readErr := udpConn.ReadFromUDPAddrPort(buffer)
			if readErr != nil {
				return
			}
			if _, writeErr := udpConn.WriteToUDPAddrPort(buffer[:n], from); writeErr != nil {
				return
			}
		}
	}()
	address := udpConn.LocalAddr().(*net.UDPAddr).AddrPort()
	for _, positive := range []struct {
		Connect  []byte
		StreamID uint32
	}{
		{Connect: wisp.Connect(1, wisp.UDPStreamType, address.Addr().String(), address.Port()), StreamID: 1},
		{Connect: wisp.Connect(2, wisp.ICMPStreamType, "100.64.0.1", 0), StreamID: 2},
	} {
		testClient := newClient()
		err = testClient.open(allExtensions)

		if err == nil {
			err = testClient.server.Input(positive.Connect)
		}
		if err != nil {
			state.Fatalf("Test of wisp.Server.Input failed, error: %s", err.Error())
		}
		// the handshake's INFO and CONTINUE
		handled := uint64(2)
		received := 0
		for index := 0; received < 8*wisp.MinDownlinkWindow; index++ {
			message := make([]byte, 8+(index*997)%9000)
			message[0] = 8
			err = testClient.server.Input(wisp.Data(positive.StreamID, message))

			if err != nil {
				state.Fatalf("Test of wisp.Server.Input failed, error: %s", err.Error())
			}
			reply, replyErr := testClient.expect(wisp.DataPacketType, positive.StreamID)
			if replyErr != nil {
				state.Fatalf("Test of wisp.Server.Input failed after %d bytes on stream %d, error: %s", received, positive.StreamID, replyErr.Error())
			}
			if len(reply.Data) != len(message) {
				state.Fatalf("Test of wisp.Server.Input failed, datagram length should be %d, length: %d", len(message), len(reply.Data))
			}
			received += len(reply.Data)
			handled++
			testClient.server.Taken(handled)
		}
		if counters := testClient.server.Counters(); counters.Dropped != 0 || counters.BytesDown != uint64(received) {
			state.Errorf("Test of wisp.Server.Input failed, counters: %+v", counters)
		}
	}
}

// Test if wisp.Server.Taken returns with the expected output: datagrams from a destination that
// sends faster than the client takes them are dropped once they are MaxDatagramsAhead ahead, large
// or small ones, on however many streams, and TCP goes on.
func TestTakenPositive(state *testing.T) {
	flood, err := net.ListenUDP("udp", net.UDPAddrFromAddrPort(netip.MustParseAddrPort("127.0.0.1:0")))

	if err != nil {
		state.Fatalf("Test of wisp.Server.Taken failed, cannot listen, error: %s", err.Error())
	}
	defer func() {
		if closeErr := flood.Close(); closeErr != nil {
			state.Errorf("Test of wisp.Server.Taken failed, cannot close, error: %s", closeErr.Error())
		}
	}()
	tcpAddress := listen(state, func(conn *net.TCPConn) (err error) {
		_, err = io.Copy(conn, conn)
		return
	})
	testClient := newClient()
	err = testClient.open(allExtensions)

	if err != nil {
		state.Fatalf("Test of wisp.Server.Taken failed, error: %s", err.Error())
	}
	address := flood.LocalAddr().(*net.UDPAddr).AddrPort()
	peers := make([]netip.AddrPort, 2)
	for index := range peers {
		err = testClient.server.Input(wisp.Connect(uint32(index+1), wisp.UDPStreamType, address.Addr().String(), address.Port()))

		if err == nil {
			err = testClient.server.Input(wisp.Data(uint32(index+1), []byte("start")))
		}
		if err != nil {
			state.Fatalf("Test of wisp.Server.Taken failed, error: %s", err.Error())
		}
		_, peers[index], err = flood.ReadFromUDPAddrPort(make([]byte, 16))

		if err != nil {
			state.Fatalf("Test of wisp.Server.Taken failed, error: %s", err.Error())
		}
	}
	handled := uint64(2)
	// the client is stuck: what reaches it until datagrams are dropped, and the most there may be
	for _, size := range []int{1200, 0, 30000} {
		dropped := testClient.server.Counters().Dropped
		datagram := make([]byte, size)
		deadline := time.Now().Add(10 * time.Second)
		for testClient.server.Counters().Dropped < dropped+100 {
			if time.Now().After(deadline) {
				state.Fatalf("Test of wisp.Server.Taken failed, datagrams of %d bytes were not dropped, counters: %+v", size, testClient.server.Counters())
			}
			for _, peer := range peers {
				if _, err = flood.WriteToUDPAddrPort(datagram, peer); err != nil {
					state.Fatalf("Test of wisp.Server.Taken failed, error: %s", err.Error())
				}
			}
		}
		received := 0
		for len(testClient.packets) > 0 {
			packet := <-testClient.packets
			if packet.Type != wisp.DataPacketType || len(packet.Data) != size {
				state.Fatalf("Test of wisp.Server.Taken failed, unexpected packet: type %#x, %d bytes", packet.Type, len(packet.Data))
			}
			received++
		}
		if received == 0 || received > 1024 || received*size > wisp.MaxDatagramsAhead {
			state.Errorf("Test of wisp.Server.Taken failed, %d datagrams of %d bytes went to a stuck client", received, size)
		}
		// what is still in the sockets is dropped too
		if err = testClient.quiet(); err != nil {
			state.Errorf("Test of wisp.Server.Taken failed, error: %s", err.Error())
		}
		handled += uint64(received)
		if size == 1200 {
			// TCP has its own credit
			err = testClient.server.Input(wisp.Connect(3, wisp.TCPStreamType, tcpAddress.Addr().String(), tcpAddress.Port()))

			if err == nil {
				_, err = testClient.expect(wisp.ContinuePacketType, 3)
			}
			if err == nil {
				err = testClient.server.Input(wisp.Data(3, []byte("tcp")))
			}
			if err == nil {
				_, err = testClient.expect(wisp.DataPacketType, 3)
			}
			if err != nil {
				state.Fatalf("Test of wisp.Server.Taken failed, error: %s", err.Error())
			}
			handled += 2
		}
		// the client goes on: so do the datagrams
		testClient.server.Taken(handled)
		if _, err = flood.WriteToUDPAddrPort([]byte("next"), peers[0]); err != nil {
			state.Fatalf("Test of wisp.Server.Taken failed, error: %s", err.Error())
		}
		next, nextErr := testClient.expect(wisp.DataPacketType, 1)
		if nextErr != nil || string(next.Data) != "next" {
			state.Fatalf("Test of wisp.Server.Taken failed, packet: %+v, error: %v", next, nextErr)
		}
		handled++
		testClient.server.Taken(handled)
	}
}

// Test if wisp.Server.Input returns with the expected errors: refused, unreachable and invalid
// connects, a client that overruns its window, and streams cut by Reset.
func TestInputNegative(state *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")

	if err != nil {
		state.Fatalf("Test of wisp.Server.Input failed, cannot listen, error: %s", err.Error())
	}
	closedPort := listener.Addr().(*net.TCPAddr).AddrPort()
	if err = listener.Close(); err != nil {
		state.Fatalf("Test of wisp.Server.Input failed, cannot close, error: %s", err.Error())
	}
	testClient := newClient()
	// no ICMP extension from this client
	err = testClient.open([]wisp.Extension{{ID: wisp.UDPExtensionID, Payload: nil}})

	if err != nil {
		state.Fatalf("Test of wisp.Server.Input failed, error: %s", err.Error())
	}
	negativeCases := []struct {
		Connect  []byte
		Expected wisp.CloseReason
	}{
		{Connect: wisp.Connect(1, wisp.TCPStreamType, "127.0.0.1", closedPort.Port()), Expected: wisp.ConnectionRefusedCloseReason},
		{Connect: wisp.Connect(2, wisp.TCPStreamType, "192.0.2.1", 80), Expected: wisp.UnreachableHostCloseReason},
		{Connect: wisp.Connect(3, wisp.UDPStreamType, "192.0.2.1", 53), Expected: wisp.UnreachableHostCloseReason},
		{Connect: wisp.Connect(4, wisp.TCPStreamType, "example.com", 80), Expected: wisp.UnreachableHostCloseReason},
		{Connect: wisp.Connect(5, wisp.TCPStreamType, "127.0.0.1", 0), Expected: wisp.InvalidInfoCloseReason},
		{Connect: wisp.Connect(6, wisp.ICMPStreamType, "127.0.0.1", 0), Expected: wisp.InvalidInfoCloseReason},
		{Connect: wisp.Connect(7, 0x03, "127.0.0.1", 80), Expected: wisp.InvalidInfoCloseReason},
	}
	for index, negative := range negativeCases {
		id := uint32(index + 1)
		err = testClient.server.Input(negative.Connect)

		if err != nil {
			state.Errorf("Test of wisp.Server.Input failed, error: %s", err.Error())
			continue
		}
		closePacket, closeErr := testClient.expect(wisp.ClosePacketType, id)
		if closeErr != nil {
			state.Errorf("Test of wisp.Server.Input failed, error: %s", closeErr.Error())
			continue
		}
		if closePacket.Reason != negative.Expected {
			state.Errorf("Test of wisp.Server.Input failed, stream %d's close reason should be %#x, reason: %#x", id, negative.Expected, closePacket.Reason)
		}
	}
	if counters := testClient.server.Counters(); counters.Refused != len(negativeCases) || counters.Active != 0 {
		state.Errorf("Test of wisp.Server.Input failed, counters: %+v", counters)
	}
	// port 9 never takes its data: the client's window runs out, and a client that goes on is cut
	err = testClient.server.Input(wisp.Connect(10, wisp.TCPStreamType, "127.0.0.1", 9))

	if err == nil {
		_, err = testClient.expect(wisp.ContinuePacketType, 10)
	}
	if err != nil {
		state.Fatalf("Test of wisp.Server.Input failed, error: %s", err.Error())
	}
	for range 2*wisp.WindowPackets + 1 {
		err = testClient.server.Input(wisp.Data(10, []byte("x")))

		if err != nil {
			state.Fatalf("Test of wisp.Server.Input failed, error: %s", err.Error())
		}
	}
	closePacket, err := testClient.expect(wisp.ClosePacketType, 10)

	if err != nil || closePacket.Reason != wisp.ThrottledCloseReason {
		state.Errorf("Test of wisp.Server.Input failed, overrun close: %+v, error: %v", closePacket, err)
	}
	// Reset cuts the destination's connection; nothing goes to the client
	closed := make(chan error, 1)
	address := listen(state, func(conn *net.TCPConn) (err error) {
		_, err = io.ReadAll(conn)
		closed <- err
		return
	})
	err = testClient.server.Input(wisp.Connect(11, wisp.TCPStreamType, address.Addr().String(), address.Port()))

	if err == nil {
		_, err = testClient.expect(wisp.ContinuePacketType, 11)
	}
	if err != nil {
		state.Fatalf("Test of wisp.Server.Input failed, error: %s", err.Error())
	}
	testClient.server.Reset()
	select {
	case readErr := <-closed:
		if readErr != nil {
			state.Errorf("Test of wisp.Server.Reset failed, the destination should see EOF, error: %s", readErr.Error())
		}
	case <-time.After(5 * time.Second):
		state.Errorf("Test of wisp.Server.Reset failed, the destination's connection stayed open")
	}
	if err = testClient.quiet(); err != nil {
		state.Errorf("Test of wisp.Server.Reset failed, error: %s", err.Error())
	}
	// a malformed packet is the client's error
	if err = testClient.server.Input([]byte{2, 1}); !errors.Is(err, wisp.ErrTruncated) {
		state.Errorf("Test of wisp.Server.Input failed, error should be %v, error: %v", wisp.ErrTruncated, err)
	}
}

// expectListening asks for a port and checks the answer.
func (testClient client) expectListening(port uint16, reason wisp.CloseReason, where string) (err error) {
	err = testClient.server.Input(wisp.Listen(port))

	if err != nil {
		return
	}
	packet, err := testClient.expect(wisp.ListeningPacketType, 0)

	if err != nil {
		return
	}
	if packet.Port != port || packet.Reason != reason || packet.Text != where {
		err = fmt.Errorf("answer about port %d was not %#x, %q instead: %+v", port, reason, where, packet)
	}
	return
}

// Test if wisp.Server lets connections in on the ports the client asked for: who it is, data and
// the ends both ways, and no more of them once the connection starts over.
func TestInputListenPositive(state *testing.T) {
	network := newDoors()
	testClient := newClientOn(network)
	// (No extension of the client's is needed for these streams.)
	if err := testClient.open(nil); err != nil {
		state.Fatalf("Cannot open, error: %s", err.Error())
	}
	if network.door(22) != nil {
		state.Fatal("A port nobody asked for takes connections")
	}
	if err := testClient.expectListening(22, wisp.Listens, "here:22"); err != nil {
		state.Fatal(err.Error())
	}
	peer := network.connect(state, 22)
	accept, err := testClient.expect(wisp.AcceptPacketType, wisp.FirstInboundID)

	if err != nil || accept.Port != 22 || accept.Value != wisp.InboundPackets || accept.Text != "100.64.0.9:50000 (laptop)" {
		state.Fatalf("wisp.Server did not say who connected instead: %+v, error: %v", accept, err)
	}
	if _, err = peer.Write([]byte("hello")); err != nil {
		state.Fatalf("Cannot write, error: %s", err.Error())
	}
	// nothing of it before the guest took the connection
	if err = testClient.quiet(); err != nil {
		state.Fatal(err.Error())
	}
	id := wisp.FirstInboundID
	if err = errors.Join(testClient.server.Input(wisp.Continue(id, 3)), testClient.server.Input(wisp.Data(id, []byte("banner")))); err != nil {
		state.Fatalf("Cannot send, error: %s", err.Error())
	}
	// as far as the client's window, then as far as its CREDIT
	data, err := testClient.expect(wisp.DataPacketType, id)

	if err != nil || string(data.Data) != "hel" {
		state.Fatalf("Data was not hel instead: %q, error: %v", data.Data, err)
	}
	if err = errors.Join(testClient.quiet(), testClient.server.Input(wisp.Credit(id, 100))); err != nil {
		state.Fatal(err.Error())
	}
	data, err = testClient.expect(wisp.DataPacketType, id)

	if err != nil || string(data.Data) != "lo" {
		state.Fatalf("Data was not lo instead: %q, error: %v", data.Data, err)
	}
	// the peer's end first; the guest still sends, then ends too
	if err = peer.CloseWrite(); err != nil {
		state.Fatalf("Cannot shut down, error: %s", err.Error())
	}
	if _, err = testClient.expect(wisp.ShutdownPacketType, id); err != nil {
		state.Fatal(err.Error())
	}
	if err = errors.Join(testClient.server.Input(wisp.Data(id, []byte(" bye"))), testClient.server.Input(wisp.Shutdown(id)), testClient.server.Input(wisp.Close(id, wisp.VoluntaryCloseReason))); err != nil {
		state.Fatalf("Cannot send, error: %s", err.Error())
	}
	answer, err := io.ReadAll(peer)

	if err != nil || string(answer) != "banner bye" {
		state.Fatalf("The peer did not get all of it instead: %q, error: %v", answer, err)
	}
	// one the guest refuses
	refused := network.connect(state, 22)
	if _, err = testClient.expect(wisp.AcceptPacketType, id+1); err != nil {
		state.Fatal(err.Error())
	}
	if err = testClient.server.Input(wisp.Close(id+1, wisp.ConnectionRefusedCloseReason)); err != nil {
		state.Fatalf("Cannot send, error: %s", err.Error())
	}
	if rest, readErr := io.ReadAll(refused); readErr != nil || len(rest) != 0 {
		state.Errorf("The refused peer was not disconnected instead: %q, error: %v", rest, readErr)
	}
	// asked twice: it has it already
	if err = errors.Join(testClient.server.Input(wisp.Listen(22)), testClient.quiet()); err != nil {
		state.Fatal(err.Error())
	}
	// the connection starts over: a door from before leads nowhere, the open one ends
	open := network.connect(state, 22)
	late := network.door(22)
	testClient.server.Reset()
	if rest, readErr := io.ReadAll(open); readErr != nil || len(rest) != 0 {
		state.Errorf("The open peer was not disconnected instead: %q, error: %v", rest, readErr)
	}
	near, far := net.Pipe()
	late(pipeConn{Conn: near})
	if _, err = far.Read(make([]byte, 1)); !errors.Is(err, io.EOF) {
		state.Errorf("A connection of before the reset was not closed instead: %v", err)
	}
	if network.door(22) != nil {
		state.Error("The port still takes connections after a reset")
	}
}

// Test if wisp.Server refuses ports it can't have, and connections beyond the limit.
func TestInputListenNegative(state *testing.T) {
	network := newDoors()
	testClient := newClientOn(network)
	if err := testClient.open(allExtensions); err != nil {
		state.Fatalf("Cannot open, error: %s", err.Error())
	}
	if err := errors.Join(testClient.expectListening(0, wisp.BlockedCloseReason, ""), testClient.expectListening(9, wisp.ListenFailedCloseReason, "")); err != nil {
		state.Fatal(err.Error())
	}
	for port := range uint16(wisp.MaxPorts) {
		if err := testClient.expectListening(100+port, wisp.Listens, fmt.Sprintf("here:%d", 100+port)); err != nil {
			state.Fatal(err.Error())
		}
	}
	if err := testClient.expectListening(200, wisp.BlockedCloseReason, ""); err != nil {
		state.Fatal(err.Error())
	}
	last := network.door(100)
	peers := make([]*net.TCPConn, wisp.MaxInbound)
	for index := range peers {
		peers[index] = network.connect(state, 100)
		if _, err := testClient.expect(wisp.AcceptPacketType, wisp.FirstInboundID+uint32(index)); err != nil {
			state.Fatal(err.Error())
		}
	}
	if network.door(100) != nil {
		state.Errorf("wisp.Server took more than %d connections", wisp.MaxInbound)
	}
	near, far := net.Pipe()
	last(pipeConn{Conn: near})
	if _, err := far.Read(make([]byte, 1)); !errors.Is(err, io.EOF) {
		state.Errorf("A connection too many was not closed instead: %v", err)
	}
	// the guest's own aren't counted with them, and one that ended makes room
	if err := testClient.server.Input(wisp.Connect(1, wisp.TCPStreamType, "192.0.2.1", 80)); err != nil {
		state.Fatalf("Cannot connect, error: %s", err.Error())
	}
	if packet, err := testClient.expect(wisp.ClosePacketType, 1); err != nil || packet.Reason != wisp.UnreachableHostCloseReason {
		state.Errorf("The guest's own connect was not tried instead: %+v, error: %v", packet, err)
	}
	if err := testClient.server.Input(wisp.Close(wisp.FirstInboundID, wisp.VoluntaryCloseReason)); err != nil {
		state.Fatalf("Cannot send, error: %s", err.Error())
	}
	if network.door(100) == nil {
		state.Error("wisp.Server takes none after one ended")
	}
	// a client that overruns its window
	stuck := newClientOn(network)
	if err := errors.Join(stuck.open(nil), stuck.expectListening(300, wisp.Listens, "here:300")); err != nil {
		state.Fatal(err.Error())
	}
	network.door(300)(newStuckConn())
	if _, err := stuck.expect(wisp.AcceptPacketType, wisp.FirstInboundID); err != nil {
		state.Fatal(err.Error())
	}
	id := wisp.FirstInboundID
	for range 2*wisp.InboundPackets + 1 {
		if err := stuck.server.Input(wisp.Data(id, []byte("x"))); err != nil {
			state.Fatalf("Cannot send, error: %s", err.Error())
		}
	}
	if packet, err := stuck.expect(wisp.ClosePacketType, id); err != nil || packet.Reason != wisp.ThrottledCloseReason {
		state.Errorf("The stream was not closed instead: %+v, error: %v", packet, err)
	}
}

// pipeConn is a TCPConn in memory, for a test's own clock.
type pipeConn struct {
	net.Conn
}

func (conn pipeConn) CloseWrite() (err error) {
	return
}

// Test if wisp.Server ends connections that only hold a place: one without a byte, and one whose
// peer takes nothing of what the guest left for it.
func TestInputListenSilent(state *testing.T) {
	synctest.Test(state, func(state *testing.T) {
		network := newDoors()
		testClient := newClientOn(network)
		if err := errors.Join(testClient.open(nil), testClient.expectListening(22, wisp.Listens, "here:22")); err != nil {
			state.Fatal(err.Error())
		}
		come := func(id uint32) (far net.Conn) {
			near, far := net.Pipe()
			network.door(22)(pipeConn{Conn: near})
			if _, err := testClient.expect(wisp.AcceptPacketType, id); err != nil {
				state.Fatal(err.Error())
			}
			if err := testClient.server.Input(wisp.Continue(id, 1<<20)); err != nil {
				state.Fatalf("Cannot send, error: %s", err.Error())
			}
			return
		}
		silent, spoken, slow := come(wisp.FirstInboundID), come(wisp.FirstInboundID+1), come(wisp.FirstInboundID+2)
		if _, err := spoken.Write([]byte("x")); err != nil {
			state.Fatalf("Cannot write, error: %s", err.Error())
		}
		if _, err := testClient.expect(wisp.DataPacketType, wisp.FirstInboundID+1); err != nil {
			state.Fatal(err.Error())
		}
		id := wisp.FirstInboundID + 2
		if err := errors.Join(testClient.server.Input(wisp.Data(id, []byte("one"))), testClient.server.Input(wisp.Data(id, []byte("two"))), testClient.server.Input(wisp.Close(id, wisp.VoluntaryCloseReason))); err != nil {
			state.Fatalf("Cannot send, error: %s", err.Error())
		}
		// (it keeps its place as long as something is left for it)
		for index := range wisp.MaxInbound - 3 {
			network.door(22)(pipeConn{Conn: newStuckConn()})
			if _, err := testClient.expect(wisp.AcceptPacketType, wisp.FirstInboundID+3+uint32(index)); err != nil {
				state.Fatal(err.Error())
			}
		}
		if network.door(22) != nil {
			state.Errorf("wisp.Server took more than %d connections", wisp.MaxInbound)
		}
		for index := range wisp.MaxInbound - 3 {
			if err := testClient.server.Input(wisp.Close(wisp.FirstInboundID+3+uint32(index), wisp.ConnectionRefusedCloseReason)); err != nil {
				state.Fatalf("Cannot send, error: %s", err.Error())
			}
		}
		time.Sleep(wisp.SilentTimeout - time.Second)
		synctest.Wait()
		buffer := make([]byte, 3)
		if _, err := io.ReadFull(slow, buffer); err != nil || string(buffer) != "one" {
			state.Errorf("The slow peer did not get what was left instead: %q, error: %v", buffer, err)
		}
		time.Sleep(2 * time.Second)
		synctest.Wait()
		if packet, err := testClient.expect(wisp.ClosePacketType, wisp.FirstInboundID); err != nil || packet.Reason != wisp.DataTimeoutCloseReason {
			state.Errorf("The silent stream was not closed instead: %+v, error: %v", packet, err)
		}
		if _, err := silent.Read(buffer); !errors.Is(err, io.EOF) {
			state.Errorf("The silent peer was not disconnected instead: %v", err)
		}
		time.Sleep(wisp.DrainTimeout)
		synctest.Wait()
		if _, err := slow.Read(buffer); !errors.Is(err, io.EOF) {
			state.Errorf("The peer that takes nothing was not disconnected instead: %v", err)
		}
		if err := testClient.quiet(); err != nil {
			state.Error(err.Error())
		}
		testClient.server.Reset()
		if _, err := spoken.Read(buffer); !errors.Is(err, io.EOF) {
			state.Errorf("The quiet peer was not kept until the reset instead: %v", err)
		}
	})
}

// Test if wisp.Server sends all a guest left when it closed, to a peer that takes it slowly, and
// not only on connections that came in.
func TestInputClosePositive(state *testing.T) {
	const total = 40 << 16
	result := make(chan int, 1)
	address := listen(state, func(conn *net.TCPConn) (err error) {
		if err = errors.Join(conn.SetReadBuffer(256<<10), conn.CloseWrite()); err != nil {
			return
		}
		time.Sleep(300 * time.Millisecond)
		n, err := io.Copy(io.Discard, conn)
		result <- int(n)
		return
	})
	testClient := newClient()
	if err := errors.Join(testClient.open(allExtensions), testClient.server.Input(wisp.Connect(1, wisp.TCPStreamType, "127.0.0.1", address.Port()))); err != nil {
		state.Fatalf("Cannot open, error: %s", err.Error())
	}
	if _, err := testClient.expect(wisp.ContinuePacketType, 1); err != nil {
		state.Fatal(err.Error())
	}
	if _, err := testClient.expect(wisp.ShutdownPacketType, 1); err != nil {
		state.Fatal(err.Error())
	}
	for range 40 {
		if err := testClient.server.Input(wisp.Data(1, make([]byte, total/40))); err != nil {
			state.Fatalf("Cannot send, error: %s", err.Error())
		}
	}
	if err := errors.Join(testClient.server.Input(wisp.Shutdown(1)), testClient.server.Input(wisp.Close(1, wisp.VoluntaryCloseReason))); err != nil {
		state.Fatalf("Cannot send, error: %s", err.Error())
	}
	if n := <-result; n != total {
		state.Errorf("The destination got %d bytes of %d", n, total)
	}
}

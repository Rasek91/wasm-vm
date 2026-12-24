// Package loopback is a stand-in for the tailnet in tests of the page's end (test/node/tailnet.mjs):
// a few servers on 127.0.0.1 inside the process (Go's in-memory network under js/wasm), ICMP echo
// answered in memory, and TEST-NET-1 (192.0.2.0/24) without a route.
package loopback

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"time"

	"github.com/Rasek91/wasm-vm/src/tailnet/pkg/internal/wisp"
)

const (
	// HTTP: GET / answers Body
	HTTPPort = 80
	// TCP: what the client sends, upper-cased, until its FIN; then the server's FIN
	UpperPort = 7
	// UDP: each datagram back (Go's in-memory network shares ports between TCP and UDP)
	EchoPort = 9
	// UDP: "<count> <size>" is answered with that many datagrams of that size, as fast as they go
	FloodPort = 19
	Body      = "hello from the loopback tailnet\n"
)

var unreachable = netip.MustParsePrefix("192.0.2.0/24")

type Network struct{}

type echoConn struct {
	replies chan []byte
	ctx     context.Context
	cancel  context.CancelFunc
}

func Start(logger *slog.Logger) (network Network, err error) {
	httpListener, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", HTTPPort))

	if err != nil {
		logger.Error("Could not listen", "error", err, "port", HTTPPort)
		return
	}
	upperListener, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", UpperPort))

	if err != nil {
		logger.Error("Could not listen", "error", err, "port", UpperPort)
		return
	}
	echoConn, err := net.ListenPacket("udp", fmt.Sprintf("127.0.0.1:%d", EchoPort))

	if err != nil {
		logger.Error("Could not listen", "error", err, "port", EchoPort)
		return
	}
	floodConn, err := net.ListenPacket("udp", fmt.Sprintf("127.0.0.1:%d", FloodPort))

	if err != nil {
		logger.Error("Could not listen", "error", err, "port", FloodPort)
		return
	}
	// HTTP server
	go func() {
		server := &http.Server{
			Handler: http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
				if _, writeErr := io.WriteString(writer, Body); writeErr != nil {
					logger.Debug("Could not answer", "error", writeErr)
				}
			}),
			ReadHeaderTimeout: 10 * time.Second,
		}
		if serveErr := server.Serve(httpListener); serveErr != nil {
			logger.Error("HTTP server stopped", "error", serveErr)
		}
	}()
	// upper-case server
	go func() {
		for {
			conn, acceptErr := upperListener.Accept()
			if acceptErr != nil {
				return
			}
			go upper(conn.(*net.TCPConn), logger)
		}
	}()
	// UDP echo server
	go func() {
		buffer := make([]byte, 65536)
		for {
			n, from, readErr := echoConn.ReadFrom(buffer)
			if readErr != nil {
				return
			}
			if _, writeErr := echoConn.WriteTo(buffer[:n], from); writeErr != nil {
				logger.Debug("Could not echo", "error", writeErr)
			}
		}
	}()
	// UDP flood server
	go flood(floodConn, logger)
	return
}

func flood(conn net.PacketConn, logger *slog.Logger) {
	buffer := make([]byte, 64)
	for {
		n, from, err := conn.ReadFrom(buffer)

		if err != nil {
			return
		}
		var count, size int
		_, err = fmt.Sscan(string(buffer[:n]), &count, &size)

		if err != nil || size < 0 || size > 65507 {
			continue
		}
		datagram := make([]byte, size)
		for range count {
			if _, writeErr := conn.WriteTo(datagram, from); writeErr != nil {
				logger.Debug("Could not flood", "error", writeErr)
				break
			}
		}
	}
}

func upper(conn *net.TCPConn, logger *slog.Logger) {
	defer func() {
		if closeErr := conn.Close(); closeErr != nil {
			logger.Debug("Could not close", "error", closeErr)
		}
	}()
	request, err := io.ReadAll(conn)

	if err != nil {
		return
	}
	_, err = conn.Write([]byte(strings.ToUpper(string(request))))

	if err != nil {
		return
	}
	err = conn.CloseWrite()

	if err != nil {
		return
	}
	// until the client closes
	if _, err = io.Copy(io.Discard, conn); err != nil {
		logger.Debug("Could not read", "error", err)
	}
}

func (network Network) DialTCP(ctx context.Context, address netip.AddrPort) (conn wisp.TCPConn, err error) {
	if unreachable.Contains(address.Addr()) {
		err = wisp.ErrUnreachable
		return
	}
	dialer := net.Dialer{}
	netConn, dialErr := dialer.DialContext(ctx, "tcp", address.String())

	if err = dialErr; err != nil {
		if strings.Contains(err.Error(), "refused") {
			err = errors.Join(wisp.ErrRefused, err)
		}
		return
	}
	conn = netConn.(*net.TCPConn)
	return
}

// Listen takes connections to 127.0.0.1, which a guest can make itself (Go's in-memory network).
func (network Network) Listen(port uint16, incoming wisp.Incoming) (where string, stop func(), err error) {
	where = fmt.Sprintf("127.0.0.1:%d", port)
	listener, err := net.Listen("tcp", where)

	if err != nil {
		return
	}
	stop = func() {
		// (an error: it is closed already)
		_ = listener.Close()
	}
	// acceptor
	go func() {
		for {
			conn, acceptErr := listener.Accept()
			if acceptErr != nil {
				return
			}
			if take := incoming(conn.RemoteAddr().String()); take != nil {
				take(conn.(*net.TCPConn))
				continue
			}
			_ = conn.Close()
		}
	}()
	return
}

func (network Network) DialUDP(ctx context.Context, address netip.AddrPort) (conn net.Conn, err error) {
	if unreachable.Contains(address.Addr()) {
		err = wisp.ErrUnreachable
		return
	}
	dialer := net.Dialer{}
	conn, err = dialer.DialContext(ctx, "udp", address.String())
	return
}

func (network Network) DialICMP(ctx context.Context, address netip.Addr) (conn net.Conn, err error) {
	if unreachable.Contains(address) {
		err = wisp.ErrUnreachable
		return
	}
	echo := &echoConn{replies: make(chan []byte, 16)}
	echo.ctx, echo.cancel = context.WithCancel(context.Background())
	conn = echo
	return
}

func (network Network) ICMPFamilies() (families byte) {
	families = wisp.ICMPIPv4 | wisp.ICMPIPv6
	return
}

// an echo request back as its reply
func (conn *echoConn) Write(message []byte) (n int, err error) {
	reply := append([]byte(nil), message...)
	reply[0] = 0
	if message[0] == 128 {
		reply[0] = 129
	}
	select {
	case conn.replies <- reply:
	default:
	}
	n = len(message)
	return
}

func (conn *echoConn) Read(data []byte) (n int, err error) {
	select {
	case reply := <-conn.replies:
		n = copy(data, reply)
	case <-conn.ctx.Done():
		err = net.ErrClosed
	}
	return
}

func (conn *echoConn) Close() (err error) {
	conn.cancel()
	return
}

func (conn *echoConn) LocalAddr() (addr net.Addr) {
	addr = &net.IPAddr{IP: net.IPv4(127, 0, 0, 1)}
	return
}

func (conn *echoConn) RemoteAddr() (addr net.Addr) {
	addr = &net.IPAddr{IP: net.IPv4(127, 0, 0, 1)}
	return
}

func (conn *echoConn) SetDeadline(deadline time.Time) (err error) {
	return
}

func (conn *echoConn) SetReadDeadline(deadline time.Time) (err error) {
	return
}

func (conn *echoConn) SetWriteDeadline(deadline time.Time) (err error) {
	return
}

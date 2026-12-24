package wisp

import (
	"context"
	"log/slog"
	"net"
	"sync"
)

// PacketType is a Wisp packet's type byte (src/wisp/frame.zig has the protocol and wasm-vm's
// extensions).
type PacketType byte

// StreamType is the kind of stream a CONNECT opens.
type StreamType byte

// CloseReason is a CLOSE packet's reason byte.
type CloseReason byte

// ExtensionID is a v2 protocol extension's id in an INFO packet.
type ExtensionID byte

const (
	ConnectPacketType  PacketType = 0x01
	DataPacketType     PacketType = 0x02
	ContinuePacketType PacketType = 0x03
	ClosePacketType    PacketType = 0x04
	InfoPacketType     PacketType = 0x05
	ShutdownPacketType PacketType = 0xe0
	CreditPacketType   PacketType = 0xe3
	// published ports: the client asks for a port, the server says whether it has it, and a
	// connection came in on it
	ListenPacketType    PacketType = 0xe5
	ListeningPacketType PacketType = 0xe6
	AcceptPacketType    PacketType = 0xe7
)

const (
	TCPStreamType  StreamType = 0x01
	UDPStreamType  StreamType = 0x02
	ICMPStreamType StreamType = 0xe1
)

const (
	VoluntaryCloseReason         CloseReason = 0x02
	NetworkErrorCloseReason      CloseReason = 0x03
	InvalidInfoCloseReason       CloseReason = 0x41
	UnreachableHostCloseReason   CloseReason = 0x42
	ConnectTimeoutCloseReason    CloseReason = 0x43
	ConnectionRefusedCloseReason CloseReason = 0x44
	DataTimeoutCloseReason       CloseReason = 0x47
	BlockedCloseReason           CloseReason = 0x48
	ThrottledCloseReason         CloseReason = 0x49
	ListenFailedCloseReason      CloseReason = 0xe1
)

const (
	UDPExtensionID                ExtensionID = 0x01
	StreamConfirmationExtensionID ExtensionID = 0x05
	HalfCloseExtensionID          ExtensionID = 0xe0
	ICMPExtensionID               ExtensionID = 0xe1
	DownlinkHalfCloseExtensionID  ExtensionID = 0xe2
	DownlinkCreditExtensionID     ExtensionID = 0xe4
	PublishExtensionID            ExtensionID = 0xe6
)

const (
	// type byte and little-endian u32 stream id
	HeaderLength = 5
	// the ICMP extension's families
	ICMPIPv4 byte = 0x01
	ICMPIPv6 byte = 0x02
	// DATA packets a TCP stream may send before the next CONTINUE (as fetchnet's)
	WindowPackets = 128
	// the smallest downlink window the downlink credit extension takes
	MinDownlinkWindow = 64 << 10
	// the largest DATA payload sent to the client
	MaxData   = 64 << 10
	MaxStream = 256
	// how far datagrams for the client (UDP and ICMP) may be ahead of what it handled (Taken), in
	// bytes with datagramOverhead for each: as much as the engine has room for (nat.zig's
	// frames_size), and as `wasm-vm wisp` buffers for a slow client
	MaxDatagramsAhead = 256 << 10
	datagramOverhead  = 256
	// Connections into the client's side (published ports), as in frame.zig: their ids, how many at
	// once, and the DATA packets the client may send on one before the next CONTINUE (what waits for
	// a slow peer stays small that way)
	FirstInboundID uint32 = 0x80000000
	EndInboundID   uint32 = 0xc0000000
	MaxInbound            = 32
	InboundPackets        = 16
	MaxPorts              = 16
	// LISTENING's reason byte for a port the client has
	Listens CloseReason = 0x00
	// the smallest ICMP echo message (type, code, checksum, identifier, sequence)
	echoHeaderLength = 8
)

// Packet is a decoded Wisp packet; its slices point into the bytes it came from.
type Packet struct {
	Type     PacketType
	StreamID uint32
	// CONNECT
	StreamType StreamType
	// (LISTEN's, LISTENING's and ACCEPT's too)
	Port uint16
	Host string
	// DATA and INFO's extension records
	Data []byte
	// CONTINUE and CREDIT
	Value uint32
	// CLOSE and LISTENING
	Reason CloseReason
	// LISTENING and ACCEPT: where, and who connected
	Text string
	// INFO
	Major, Minor byte
}

// Extension is one record of an INFO packet.
type Extension struct {
	ID      ExtensionID
	Payload []byte
}

// Counters say what the server did, for the page's status line.
type Counters struct {
	Streams   int    `json:"streams"`
	Active    int    `json:"active"`
	TCP       int    `json:"tcp"`
	UDP       int    `json:"udp"`
	ICMP      int    `json:"icmp"`
	Refused   int    `json:"refused"`
	Dropped   int    `json:"dropped"`
	BytesUp   uint64 `json:"bytesUp"`
	BytesDown uint64 `json:"bytesDown"`
}

// Server is the server end of the engine's Wisp connection: every stream becomes a connection
// of `network` (the tailnet).
type Server struct {
	mutex   *sync.Mutex
	network Network
	send    func(packet []byte)
	logger  *slog.Logger
	streams map[uint32]*stream
	// the connection's context: cancelled by Reset
	ctx    context.Context
	cancel context.CancelFunc
	// what the client's INFO took
	halfClose         bool
	downlinkHalfClose bool
	creditWindow      uint32
	icmpFamilies      byte
	counters          Counters
	// packets sent since Open, and the datagrams among them that the client hasn't handled yet, in
	// order, with their sizes' sum
	sent    uint64
	waiting []waiting
	ahead   int
	// the ports the client asked for, with what stops each; the connections that came in on them,
	// and the next one's stream id
	listening   map[uint16]func()
	inbound     int
	nextInbound uint32
}

// waiting is a datagram on its way to the client: which packet since Open it is, and what it
// counts for (MaxDatagramsAhead).
type waiting struct {
	number uint64
	size   int
}

// item is what a stream's writer does next: write a DATA packet's bytes (none for an empty
// datagram), the client's SHUTDOWN, or its CLOSE after all of that.
type item struct {
	data     []byte
	shutdown bool
	last     bool
}

// stream is one TCP, UDP or ICMP stream and its connection.
type stream struct {
	id     uint32
	kind   StreamType
	conn   net.Conn
	ctx    context.Context
	cancel context.CancelFunc
	// the client's DATA and SHUTDOWN for the writer, in order
	queue chan item
	// the CONTINUE window; DATA packets queued, and those the client may still send under it (TCP)
	window      uint32
	queued      uint32
	outstanding uint32
	// bytes the TCP stream may still send the client (downlink credit), and a wake-up for its
	// reader
	credit        bool
	allowance     int64
	creditChannel chan struct{}
	// the client's SHUTDOWN arrived, and went out (the FIN); the destination's FIN reached the
	// client
	shutdownReceived bool
	shutdownSent     bool
	shutdownDown     bool
	closed           bool
	// the client closed it, and the writer still has what came before that
	draining bool
	// it came in on a published port; the client took it; there was data, either way
	inbound  bool
	accepted bool
	active   bool
}

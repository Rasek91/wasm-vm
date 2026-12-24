package tailnet

import (
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync"

	"github.com/Rasek91/wasm-vm/src/tailnet/pkg/internal/wisp"
	"tailscale.com/tailcfg"
	"tailscale.com/types/netmap"
)

// NewPorts is a node that takes no connections yet. `name` says who has an address ("": unknown).
func NewPorts(name func(address netip.Addr) string) (ports *Ports) {
	ports = &Ports{mutex: &sync.Mutex{}, incoming: map[uint16]wisp.Incoming{}, name: name}
	return
}

// Listen gives `incoming` the connections to a port until `stop`.
func (ports *Ports) Listen(port uint16, incoming wisp.Incoming) (stop func()) {
	ports.mutex.Lock()
	defer ports.mutex.Unlock()
	ports.incoming[port] = incoming
	stop = func() {
		ports.mutex.Lock()
		defer ports.mutex.Unlock()
		delete(ports.incoming, port)
	}
	return
}

// Flow decides about a TCP connection from the tailnet, for netstack's GetTCPHandlerForFlow: one to
// a port nobody listens on is refused (a nil handler: an RST), so nothing ever gets to netstack's
// default, which would connect it to this machine's loopback. The tailnet's access rules had their
// say before (Tailscale's packet filter).
func (ports *Ports) Flow(source netip.AddrPort, destination netip.AddrPort) (handler func(conn net.Conn), intercept bool) {
	intercept = true
	ports.mutex.Lock()
	incoming := ports.incoming[destination.Port()]
	ports.mutex.Unlock()
	if incoming == nil {
		return
	}
	from := source.String()
	if name := ports.name(source.Addr()); name != "" {
		from += " (" + name + ")"
	}
	take := incoming(from)
	if take == nil {
		return
	}
	handler = func(conn net.Conn) {
		take(conn.(wisp.TCPConn))
	}
	return
}

// PeerName is the name of the tailnet's machine with this address ("": none has it).
func PeerName(networkMap *netmap.NetworkMap, address netip.Addr) (name string) {
	if networkMap == nil {
		return
	}
	for _, node := range append([]tailcfg.NodeView{networkMap.SelfNode}, networkMap.Peers...) {
		if node.Valid() && slices.ContainsFunc(node.Addresses().AsSlice(), func(prefix netip.Prefix) bool {
			return prefix.Addr() == address
		}) {
			name = ShortName(node.Name())
			return
		}
	}
	return
}

// Listen lets the tailnet connect to a port of the node (wisp.Network).
func (node *Node) Listen(port uint16, incoming wisp.Incoming) (where string, stop func(), err error) {
	stop = node.ports.Listen(port, incoming)
	var addresses []string
	if networkMap := node.backend.NetMapWithPeers(); networkMap != nil {
		for _, prefix := range networkMap.GetAddresses().All() {
			addresses = append(addresses, netip.AddrPortFrom(prefix.Addr(), port).String())
		}
	}
	where = strings.Join(addresses, ", ")
	return
}

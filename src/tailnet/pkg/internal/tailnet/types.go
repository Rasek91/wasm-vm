package tailnet

import (
	"context"
	"log/slog"
	"net"
	"net/netip"
	"sync"

	"github.com/Rasek91/wasm-vm/src/tailnet/pkg/internal/wisp"
	"tailscale.com/ipn/ipnlocal"
	"tailscale.com/net/dns"
	"tailscale.com/net/tstun"
	"tailscale.com/tailcfg"
	"tailscale.com/wgengine/netstack"
)

// Config is the node's login and options, from the page's URL fragment.
type Config struct {
	// a Tailscale auth key (tskey-auth-...); empty: Tailscale's interactive login
	AuthKey string
	// the coordination server; empty: Tailscale's
	ControlURL string
	Hostname   string
	// the exit node for the internet: empty for none, "auto" for the first online one, or a
	// node's name or Tailscale IP
	ExitNode string
	// Tailscale's own logs to the console
	Verbose bool
}

// Status is what the page shows.
type Status struct {
	// NoState, NeedsLogin, NeedsMachineAuth, Starting, Running, Stopped
	State string `json:"state"`
	// Tailscale's login page, while it waits for one
	LoginURL  string   `json:"loginURL,omitzero"`
	Self      string   `json:"self,omitzero"`
	Addresses []string `json:"addresses,omitzero"`
	Peers     int      `json:"peers"`
	// the exit node in use (its name), and what the page asked for
	ExitNode       string `json:"exitNode,omitzero"`
	ExitNodeWanted string `json:"exitNodeWanted,omitzero"`
	// the exit node is set, but no ping has come back through it yet
	ExitNodePending bool       `json:"exitNodePending,omitzero"`
	ExitNodes       []ExitNode `json:"exitNodes,omitzero"`
	Error           string     `json:"error,omitzero"`
	// Tailscale's health warnings that matter in the page (the coordination server, the relays, the
	// login, the exit node), by code
	Warnings []Warning `json:"warnings,omitzero"`
}

// Warning is one of Tailscale's health warnings.
type Warning struct {
	// e.g. login-state, no-derp-home, derp-region-error, not-in-map-poll
	Code  string `json:"code"`
	Title string `json:"title"`
	Text  string `json:"text"`
	// low, medium, high
	Severity            string `json:"severity"`
	ImpactsConnectivity bool   `json:"impactsConnectivity,omitzero"`
}

// ExitNode is a peer that offers itself as an exit node.
type ExitNode struct {
	Name   string `json:"name"`
	Online bool   `json:"online"`
	// the tailnet's admin approved its exit routes: without that it can't be used
	Approved bool `json:"approved"`
}

// Node is the page's tailnet node, and the network the Wisp server's streams go to.
type Node struct {
	mutex    *sync.Mutex
	config   Config
	backend  *ipnlocal.LocalBackend
	netstack *netstack.Impl
	tun      *tstun.Wrapper
	dns      *dns.Manager
	notify   func(status Status)
	logger   *slog.Logger
	status   Status
	// the status the page got last
	reported Status
	// the exit node the page asked for, and whether it is set in the prefs
	exitNodeWanted  string
	exitNodeApplied bool
	// the exit node whose path answered a ping (or that got its chance), and a check under way
	exitNodeReady    tailcfg.StableNodeID
	exitNodeChecking bool
	loginStarted     bool
	// ICMP echo identifier -> its stream's conn
	pingers   map[uint16]*pingConn
	nextIdent uint16
	// who gets the connections from the tailnet
	ports *Ports
}

// Ports has who gets the connections that come in on each port of the node.
type Ports struct {
	mutex    *sync.Mutex
	incoming map[uint16]wisp.Incoming
	name     func(address netip.Addr) string
}

// pingConn is an ICMP echo "socket": requests go into the tailnet as packets from the node's
// address, replies come back through the tun's inbound hook.
type pingConn struct {
	node        *Node
	ident       uint16
	source      netip.Addr
	destination netip.Addr
	replies     chan []byte
	ctx         context.Context
	cancel      context.CancelFunc
}

// dnsConn answers DNS queries with Tailscale's resolver (MagicDNS names, and the rest forwarded
// as the tailnet's DNS settings say, through the exit node's resolver if one is in use).
type dnsConn struct {
	node    *Node
	replies chan []byte
	ctx     context.Context
	cancel  context.CancelFunc
}

// dnsTCPConn is the same over TCP (two-byte length prefixes), on a pipe.
type dnsTCPConn struct {
	net.Conn
}

// address is a stand-in net.Addr for the in-memory conns.
type address struct {
	network string
	value   string
}

package tailnet

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"log"
	"log/slog"
	"net"
	"net/netip"
	"reflect"
	"slices"
	"strings"
	"sync"
	"time"

	"tailscale.com/control/controlclient"
	"tailscale.com/envknob"
	"tailscale.com/health"
	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnauth"
	"tailscale.com/ipn/ipnlocal"
	"tailscale.com/ipn/store/mem"
	"tailscale.com/net/netns"
	"tailscale.com/net/packet"
	"tailscale.com/net/tsaddr"
	"tailscale.com/net/tsdial"
	"tailscale.com/net/tstun"
	"tailscale.com/tailcfg"
	"tailscale.com/tsd"
	"tailscale.com/types/logid"
	"tailscale.com/types/netmap"
	"tailscale.com/wgengine"
	"tailscale.com/wgengine/filter"
	"tailscale.com/wgengine/netstack"
)

const (
	DefaultHostname = "wasm-vm"
	AutoExitNode    = "auto"
	pollInterval    = 2 * time.Second
	// how long the exit node gets to answer a ping before it is used anyway
	exitNodeCheckTimeout = 15 * time.Second
	// a connection that came in and is quiet: when its peer is asked whether it is still there, and
	// how often then (netstack's defaults keep the place of one that is gone for over two hours)
	keepaliveIdle     = "1m"
	keepaliveInterval = "15s"
)

// health warnings that say nothing about the page's node: updates, logging, the OS's networking
// (a page has no UDP nor IP forwarding of its own), the start
var ignoredWarnings = []string{
	"update-available",
	"security-update-available",
	"is-using-unstable-version",
	"local-log-config-error",
	"apply-disk-config",
	"test-warnable",
	"warming-up",
	"ip-forwarding-off",
	"no-udp4-bind",
	"tls-cert-pending",
}

// Start joins the tailnet as an ephemeral node (it goes away soon after the page does), the way
// Tailscale's browser client (cmd/tsconnect) does: userspace networking (gVisor's netstack) and
// the control server and DERP relays over WebSockets and fetch(). It logs in with the config's
// auth key, or else with Tailscale's login page (Status.LoginURL). `notify` gets every change of
// the status. Tailscale's logs aren't uploaded anywhere (no logtail).
func Start(config Config, notify func(status Status), logger *slog.Logger) (node *Node, err error) {
	netns.SetEnabled(false)
	logf := func(format string, args ...any) {}
	if config.Verbose {
		logf = log.Printf
	}
	if config.Hostname == "" {
		config.Hostname = DefaultHostname
	}
	controlURL := cmp.Or(config.ControlURL, ipn.DefaultControlURL)
	node = &Node{
		mutex:          &sync.Mutex{},
		config:         config,
		notify:         notify,
		logger:         logger,
		status:         Status{State: ipn.NoState.String()},
		exitNodeWanted: config.ExitNode,
		pingers:        map[uint16]*pingConn{},
		nextIdent:      uint16(time.Now().UnixNano()),
	}
	system := tsd.NewSystem()
	system.Set(new(mem.Store))
	dialer := &tsdial.Dialer{Logf: logf}
	dialer.SetBus(system.Bus.Get())
	engine, err := wgengine.NewUserspaceEngine(logf, wgengine.Config{
		Dialer:        dialer,
		SetSubsystem:  system.Set,
		ControlKnobs:  system.ControlKnobs(),
		HealthTracker: system.HealthTracker.Get(),
		ExtraRootCAs:  system.ExtraRootCAs,
		Metrics:       system.UserMetricsRegistry(),
		EventBus:      system.Bus.Get(),
	})

	if err != nil {
		logger.Error("Could not create the WireGuard engine", "error", err)
		return
	}
	system.Set(engine)
	stack, err := netstack.Create(logf, system.Tun.Get(), engine, system.MagicSock.Get(), dialer, system.DNSManager.Get(), system.ProxyMapper())

	if err != nil {
		logger.Error("Could not create the netstack", "error", err)
		return
	}
	system.Set(stack)
	envknob.Setenv("TS_NETSTACK_KEEPALIVE_IDLE", keepaliveIdle)
	envknob.Setenv("TS_NETSTACK_KEEPALIVE_INTERVAL", keepaliveInterval)
	node.ports = NewPorts(func(address netip.Addr) string {
		return PeerName(node.backend.NetMapWithPeers(), address)
	})
	stack.GetTCPHandlerForFlow = node.ports.Flow
	stack.ProcessLocalIPs = true
	stack.ProcessSubnets = true
	dialer.UseNetstackForIP = func(ip netip.Addr) bool {
		return true
	}
	dialer.NetstackDialTCP = func(ctx context.Context, destination netip.AddrPort) (conn net.Conn, err error) {
		// not the *gonet.TCPConn itself: a nil one wouldn't be a nil interface
		tcpConn, dialErr := stack.DialContextTCP(ctx, destination)
		if err = dialErr; err == nil {
			conn = tcpConn
		}
		return
	}
	dialer.NetstackDialUDP = func(ctx context.Context, destination netip.AddrPort) (conn net.Conn, err error) {
		udpConn, dialErr := stack.DialContextUDP(ctx, destination)
		if err = dialErr; err == nil {
			conn = udpConn
		}
		return
	}
	system.NetstackRouter.Set(true)
	node.netstack = stack
	node.tun = system.Tun.Get()
	node.dns = system.DNSManager.Get()
	// echo replies for the pingers, before the packet filter and netstack see them
	previous := node.tun.PreFilterPacketInboundFromWireGuard
	node.tun.PreFilterPacketInboundFromWireGuard = func(parsed *packet.Parsed, wrapper *tstun.Wrapper) (response filter.Response) {
		if node.inbound(parsed) {
			response = filter.DropSilently
			return
		}
		response = filter.Accept
		if previous != nil {
			response = previous(parsed, wrapper)
		}
		return
	}
	node.tun.Start()
	privateID, err := logid.NewPrivateID()

	if err != nil {
		logger.Error("Could not make a log id", "error", err)
		return
	}
	backend, err := ipnlocal.NewLocalBackend(logf, privateID.Public(), system, controlclient.LoginEphemeral)

	if err != nil {
		logger.Error("Could not create the local backend", "error", err)
		return
	}
	err = stack.Start(backend)

	if err != nil {
		logger.Error("Could not start the netstack", "error", err)
		return
	}
	node.backend = backend
	backend.SetNotifyCallback(node.notified)
	// login
	go func() {
		startErr := backend.Start(ipn.Options{
			UpdatePrefs: &ipn.Prefs{
				ControlURL: controlURL,
				// the tailnet's DNS settings: MagicDNS, its nameservers, the exit node's resolver
				CorpDNS:     true,
				RouteAll:    true,
				WantRunning: true,
				Hostname:    config.Hostname,
			},
			AuthKey: config.AuthKey,
		})
		if startErr != nil {
			logger.Error("Could not start Tailscale", "error", startErr)
			node.mutex.Lock()
			node.status.Error = startErr.Error()
			node.mutex.Unlock()
		}
		node.refresh()
	}()
	// status poller: peers come and go, exit nodes get approved
	go func() {
		for range time.Tick(pollInterval) {
			node.refresh()
		}
	}()
	return
}

// notified takes Tailscale's notifications: the state, the login page, errors.
func (node *Node) notified(notification ipn.Notify) {
	login := false
	node.mutex.Lock()
	if notification.State != nil {
		state := *notification.State
		node.status.State = state.String()
		switch state {
		case ipn.NeedsLogin:
			// a new node needs a login even with an auth key: Start alone doesn't log in (as tsnet does)
			login = !node.loginStarted
			node.loginStarted = node.loginStarted || login
		case ipn.Running:
			node.status.LoginURL = ""
			node.status.Error = ""
		}
	}
	if notification.BrowseToURL != nil {
		node.status.LoginURL = *notification.BrowseToURL
	}
	if notification.ErrMessage != nil {
		node.status.Error = *notification.ErrMessage
	}
	if notification.Health != nil {
		node.status.Warnings = Warnings(notification.Health)
	}
	node.mutex.Unlock()
	if login {
		// with an auth key the node registers with it, without one Tailscale's login page comes
		go func() {
			if loginErr := node.backend.StartLoginInteractive(context.Background()); loginErr != nil {
				node.logger.Error("Could not start the interactive login", "error", loginErr)
			}
		}()
	}
	go node.refresh()
}

// Login asks for a new login page (the last one expired).
func (node *Node) Login() {
	go func() {
		if loginErr := node.backend.StartLoginInteractive(context.Background()); loginErr != nil {
			node.logger.Error("Could not start the interactive login", "error", loginErr)
		}
	}()
}

// Logout removes the node from the tailnet now, rather than when its control server notices.
func (node *Node) Logout() {
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if logoutErr := node.backend.Logout(ctx, ipnauth.Self); logoutErr != nil {
			node.logger.Debug("Could not log out", "error", logoutErr)
		}
	}()
}

// SetExitNode picks the exit node for the internet: "" for none, AutoExitNode, a name or an IP.
func (node *Node) SetExitNode(name string) {
	node.mutex.Lock()
	node.exitNodeWanted = name
	node.exitNodeApplied = false
	node.mutex.Unlock()
	node.refresh()
}

func (node *Node) Status() (status Status) {
	node.mutex.Lock()
	defer node.mutex.Unlock()
	status = node.status
	return
}

// refresh recomputes the status from the netmap, sets the exit node the page asked for once it
// is there, and tells the page what changed.
func (node *Node) refresh() {
	networkMap := node.backend.NetMapWithPeers()
	prefs := node.backend.Prefs()
	node.mutex.Lock()
	wanted, applied := node.exitNodeWanted, node.exitNodeApplied
	node.mutex.Unlock()
	exitNodes := ExitNodes(networkMap)
	var note string
	if !applied && networkMap != nil {
		id, resolveErr := ResolveExitNode(networkMap, wanted)
		switch {
		case resolveErr != nil:
			note = resolveErr.Error()
		case id != prefs.ExitNodeID():
			_, editErr := node.backend.EditPrefs(&ipn.MaskedPrefs{ExitNodeID: id, ExitNodeIDSet: true})
			if editErr != nil {
				node.logger.Error("Could not set the exit node", "error", editErr, "exitNode", wanted)
				note = editErr.Error()
				break
			}
			applied = true
			prefs = node.backend.Prefs()
		default:
			applied = true
		}
	}
	node.mutex.Lock()
	defer node.mutex.Unlock()
	if node.exitNodeWanted != wanted {
		// changed meanwhile: the next refresh applies it
		return
	}
	node.exitNodeApplied = applied
	status := node.status
	status.ExitNodeWanted = wanted
	status.ExitNodes = exitNodes
	status.ExitNode, status.ExitNodePending = "", false
	status.Self, status.Addresses, status.Peers = "", nil, 0
	if networkMap != nil {
		status.Self = ShortName(networkMap.SelfName())
		for _, prefix := range networkMap.GetAddresses().All() {
			status.Addresses = append(status.Addresses, prefix.Addr().String())
		}
		status.Peers = len(networkMap.Peers)
		for _, peer := range networkMap.Peers {
			if peer.StableID() != prefs.ExitNodeID() || prefs.ExitNodeID() == "" {
				continue
			}
			// the exit node counts once a ping comes back through it: until Tailscale has set up
			// its routes and WireGuard, the engine's IPv6 check and the first DNS answers would fail
			if node.exitNodeReady == peer.StableID() {
				status.ExitNode = ShortName(peer.Name())
				break
			}
			status.ExitNodePending = true
			if !node.exitNodeChecking && peer.Addresses().Len() > 0 {
				node.exitNodeChecking = true
				go node.checkExitNode(peer.StableID(), peer.Addresses().At(0).Addr())
			}
		}
	}
	if wanted != "" && status.ExitNode == "" && note == "" {
		note = fmt.Sprintf("exit node %q: waiting for it", wanted)
	}
	if note != "" {
		status.Error = note
	} else if strings.HasPrefix(status.Error, "exit node") {
		status.Error = ""
	}
	node.status = status
	if reflect.DeepEqual(status, node.reported) {
		return
	}
	node.reported = status
	node.notify(status)
}

// checkExitNode pings the exit node through WireGuard (TSMP) until it answers, for up to
// exitNodeCheckTimeout; then the exit node counts as ready either way.
func (node *Node) checkExitNode(id tailcfg.StableNodeID, address netip.Addr) {
	ctx, cancel := context.WithTimeout(context.Background(), exitNodeCheckTimeout)
	defer cancel()
	for ctx.Err() == nil {
		attemptCtx, attemptCancel := context.WithTimeout(ctx, 3*time.Second)
		result, err := node.backend.Ping(attemptCtx, address, tailcfg.PingTSMP, 0)
		attemptCancel()

		if err == nil && result.Err != "" {
			err = errors.New(result.Err)
		}

		if err == nil {
			node.logger.Debug("Exit node answers", "exitNode", id, "latency", result.LatencySeconds)
			break
		}
		node.logger.Debug("Exit node doesn't answer yet", "exitNode", id, "error", err)
		select {
		case <-ctx.Done():
		case <-time.After(500 * time.Millisecond):
		}
	}
	if ctx.Err() != nil {
		node.logger.Warn("Exit node didn't answer a ping, using it anyway", "exitNode", id)
	}
	node.mutex.Lock()
	node.exitNodeReady = id
	node.exitNodeChecking = false
	node.mutex.Unlock()
	node.refresh()
}

// Warnings lists Tailscale's health warnings that matter in the page, by code.
func Warnings(state *health.State) (warnings []Warning) {
	for code, unhealthy := range state.Warnings {
		if slices.Contains(ignoredWarnings, string(code)) {
			continue
		}
		warnings = append(warnings, Warning{
			Code:                string(code),
			Title:               unhealthy.Title,
			Text:                unhealthy.Text,
			Severity:            string(unhealthy.Severity),
			ImpactsConnectivity: unhealthy.ImpactsConnectivity,
		})
	}
	slices.SortFunc(warnings, func(a, b Warning) int {
		return cmp.Compare(a.Code, b.Code)
	})
	return
}

// ShortName is a node's name without the tailnet's domain.
func ShortName(name string) (short string) {
	short, _, _ = strings.Cut(strings.TrimSuffix(name, "."), ".")
	return
}

// ExitNodes lists the peers that offer to be exit nodes, by name.
func ExitNodes(networkMap *netmap.NetworkMap) (exitNodes []ExitNode) {
	if networkMap == nil {
		return
	}
	for _, peer := range networkMap.Peers {
		approved := tsaddr.ContainsExitRoutes(peer.AllowedIPs())
		if !approved && !tsaddr.ContainsExitRoutes(peer.Hostinfo().RoutableIPs()) {
			continue
		}
		exitNodes = append(exitNodes, ExitNode{Name: ShortName(peer.Name()), Online: peer.Online().GetOr(false), Approved: approved})
	}
	slices.SortFunc(exitNodes, func(a, b ExitNode) int {
		return cmp.Compare(a.Name, b.Name)
	})
	return
}

// ResolveExitNode finds the exit node `wanted` names ("" none, AutoExitNode the first online one,
// a name or a Tailscale IP); it must be approved.
func ResolveExitNode(networkMap *netmap.NetworkMap, wanted string) (id tailcfg.StableNodeID, err error) {
	if wanted == "" {
		return
	}
	address, parseErr := netip.ParseAddr(wanted)
	candidates := slices.Clone(networkMap.Peers)
	slices.SortFunc(candidates, func(a, b tailcfg.NodeView) int {
		return cmp.Compare(a.Name(), b.Name())
	})
	for _, peer := range candidates {
		var matches bool
		switch {
		case wanted == AutoExitNode:
			matches = peer.Online().GetOr(false) && tsaddr.ContainsExitRoutes(peer.AllowedIPs())
		case parseErr == nil:
			matches = slices.ContainsFunc(peer.Addresses().AsSlice(), func(prefix netip.Prefix) bool {
				return prefix.Addr() == address
			})
		default:
			matches = strings.EqualFold(ShortName(peer.Name()), wanted) || strings.EqualFold(strings.TrimSuffix(peer.Name(), "."), wanted)
		}
		if !matches {
			continue
		}
		if !tsaddr.ContainsExitRoutes(peer.AllowedIPs()) {
			err = fmt.Errorf("%w: exit node %q is not approved in the tailnet's admin console", ErrNoExitNode, wanted)
			return
		}
		id = peer.StableID()
		return
	}
	err = fmt.Errorf("%w: exit node %q: no such peer that offers it", ErrNoExitNode, wanted)
	if wanted == AutoExitNode {
		err = fmt.Errorf("%w: exit node %q: no online, approved exit node", ErrNoExitNode, wanted)
	}
	return
}

// Route says whether the tailnet reaches `destination`: a peer's address or one of its subnet
// routes, or anything through the exit node in use.
func Route(networkMap *netmap.NetworkMap, exitNode tailcfg.StableNodeID, destination netip.Addr) (err error) {
	if networkMap == nil {
		err = ErrNotRunning
		return
	}
	for _, prefix := range networkMap.GetAddresses().All() {
		if prefix.Contains(destination) {
			return
		}
	}
	for _, peer := range networkMap.Peers {
		for _, prefix := range peer.AllowedIPs().All() {
			if prefix.Contains(destination) && (prefix.Bits() > 0 || (exitNode != "" && peer.StableID() == exitNode)) {
				return
			}
		}
	}
	err = errors.New("no peer, subnet route or exit node for it")
	return
}

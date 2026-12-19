package tailnet

import "errors"

var (
	ErrNotRunning   = errors.New("the tailnet node is not running")
	ErrNoExitNode   = errors.New("no such exit node")
	ErrNoAddress    = errors.New("the node has no address of that family")
	ErrNotEcho      = errors.New("not an ICMP echo request")
	ErrConnClosed   = errors.New("connection closed")
	ErrBadDNSLength = errors.New("bad DNS message length")
)

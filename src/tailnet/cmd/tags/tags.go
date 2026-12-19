// tags prints the -tags for tailnet.wasm: a ts_omit_<feature> for every Tailscale feature the
// page's node doesn't need (as cmd/tsconnect's wasmbuild does, plus exit nodes, minus log upload).
package main

import (
	"fmt"
	"strings"

	"tailscale.com/feature/featuretags"
)

var keep = []featuretags.FeatureTag{
	// the control server's requests to the node
	"c2n",
	// MagicDNS, and DNS through the exit node
	"dns",
	"health",
	// the state and login notifications
	"ipnbus",
	// userspace networking: a browser has no TUN
	"netstack",
	// the internet through an exit node (with its DNS over the peer API)
	"useexitnode",
}

func main() {
	fmt.Println(strings.Join(featuretags.MinTags(keep...), ","))
}

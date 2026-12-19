//go:build js && wasm

package main

import "github.com/Rasek91/wasm-vm/src/tailnet/pkg/cmd"

func main() {
	cmd.Execute()
}

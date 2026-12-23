//go:build js && wasm

// tailnet.wasm: the Tailscale network's end in the page (web/tailnet.js). The engine talks Wisp to
// it as to a Wisp server, and its streams go into the owner's tailnet through Tailscale's
// userspace node (pkg/internal/tailnet), to peers directly and to the internet through an exit
// node.
//
// It sets globalThis.tailnetStart(config, callbacks), which returns the backend's functions:
//
//	config:    { authKey, controlURL, hostname, exitNode, verbose, loopback }
//	callbacks: { send(Uint8Array): a Wisp packet for the engine, status(json): the node's status }
//	returns:   { open(), reset(), input(Uint8Array) -> error string or null, taken(packets): how
//	             many packets since open() the engine handled, setExitNode(name), login(), logout(),
//	             counters() -> json }
//
// With `loopback` there is no tailnet: test servers on 127.0.0.1 instead (pkg/internal/loopback).
package cmd

import (
	"encoding/json"
	"log/slog"
	"os"
	"syscall/js"

	"github.com/Rasek91/wasm-vm/src/tailnet/pkg/internal/loopback"
	"github.com/Rasek91/wasm-vm/src/tailnet/pkg/internal/tailnet"
	"github.com/Rasek91/wasm-vm/src/tailnet/pkg/internal/wisp"
)

func Execute() {
	js.Global().Set("tailnetStart", js.FuncOf(func(this js.Value, args []js.Value) any {
		if len(args) != 2 {
			return js.ValueOf("usage: tailnetStart(config, callbacks)")
		}
		return start(args[0], args[1])
	}))
	// the runtime stays up for the callbacks
	select {}
}

func text(config js.Value, name string) (value string) {
	if field := config.Get(name); field.Type() == js.TypeString {
		value = field.String()
	}
	return
}

func start(config js.Value, callbacks js.Value) (backend any) {
	level := slog.LevelInfo
	verbose := config.Get("verbose").Truthy()
	if verbose {
		level = slog.LevelDebug
	}
	logger := slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{Level: level})).With("component", "tailnet")
	sendCallback := callbacks.Get("send")
	statusCallback := callbacks.Get("status")
	send := func(packet []byte) {
		array := js.Global().Get("Uint8Array").New(len(packet))
		js.CopyBytesToJS(array, packet)
		sendCallback.Invoke(array)
	}
	notify := func(status tailnet.Status) {
		statusJSON, err := json.Marshal(status)

		if err != nil {
			logger.Error("Could not encode the status", "error", err)
			return
		}
		statusCallback.Invoke(string(statusJSON))
	}
	var network wisp.Network
	var node *tailnet.Node
	if config.Get("loopback").Truthy() {
		loopbackNetwork, err := loopback.Start(logger)

		if err != nil {
			backend = js.ValueOf(err.Error())
			return
		}
		network = loopbackNetwork
		notify(tailnet.Status{State: "Running", Self: "loopback"})
	} else {
		var err error
		node, err = tailnet.Start(tailnet.Config{
			AuthKey:    text(config, "authKey"),
			ControlURL: text(config, "controlURL"),
			Hostname:   text(config, "hostname"),
			ExitNode:   text(config, "exitNode"),
			Verbose:    verbose,
		}, notify, logger)

		if err != nil {
			backend = js.ValueOf(err.Error())
			return
		}
		network = node
	}
	server := wisp.New(network, send, logger)
	function := func(body func(args []js.Value) any) js.Func {
		return js.FuncOf(func(this js.Value, args []js.Value) any {
			return body(args)
		})
	}
	backend = map[string]any{
		"open": function(func(args []js.Value) any {
			server.Open()
			return nil
		}),
		"reset": function(func(args []js.Value) any {
			server.Reset()
			return nil
		}),
		"input": function(func(args []js.Value) any {
			packet := make([]byte, args[0].Get("length").Int())
			js.CopyBytesToGo(packet, args[0])
			if err := server.Input(packet); err != nil {
				return err.Error()
			}
			return nil
		}),
		"taken": function(func(args []js.Value) any {
			server.Taken(uint64(args[0].Float()))
			return nil
		}),
		"setExitNode": function(func(args []js.Value) any {
			if node != nil {
				node.SetExitNode(args[0].String())
			}
			return nil
		}),
		"login": function(func(args []js.Value) any {
			if node != nil {
				node.Login()
			}
			return nil
		}),
		"logout": function(func(args []js.Value) any {
			if node != nil {
				node.Logout()
			}
			return nil
		}),
		"counters": function(func(args []js.Value) any {
			countersJSON, err := json.Marshal(server.Counters())

			if err != nil {
				return "{}"
			}
			return string(countersJSON)
		}),
	}
	return
}

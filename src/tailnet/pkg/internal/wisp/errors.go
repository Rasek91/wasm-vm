package wisp

import "errors"

var (
	ErrTruncated    = errors.New("truncated wisp packet")
	ErrUnknownType  = errors.New("unknown wisp packet type")
	ErrUnreachable  = errors.New("no route to the host")
	ErrRefused      = errors.New("connection refused")
	ErrTimeout      = errors.New("connect timed out")
	ErrNotSupported = errors.New("stream type not supported")
)

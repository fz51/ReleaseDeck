package main

import (
	"io"
	"os"
	"releasedeck/core"
)

func main() {
	if len(os.Args) == 1 {
		run(os.Stdin, os.Stdout)
		return
	}
	if len(os.Args) != 2 || os.Args[1] != "--direct-v1" || !startCodec() {
		os.Exit(1)
	}
}

func run(input io.Reader, output io.Writer) {
	request, err := io.ReadAll(io.LimitReader(input, 64*1024+1))
	var result []byte
	if err != nil {
		result = []byte(`{"v":1,"ok":false,"error":"unavailable"}`)
	} else {
		result = core.Handle(request)
	}
	// No argv, listener, diagnostics, or additional protocol records.
	_, _ = output.Write(result)
}

func startCodec() bool {
	n, err := os.Stdout.Write([]byte("RDC1"))
	return n == 4 && err == nil && runCodec(os.Stdin, os.Stdout)
}

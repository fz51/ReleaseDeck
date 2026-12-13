package main

import (
	"encoding/binary"
	"io"
	"releasedeck/core"
)

// The dedicated stdin/stdout pair is owned by one local transfer. Requests
// contain only a frame or a segment. Never print input, paths or diagnostics.
func runCodec(input io.Reader, output io.Writer) (ok bool) {
	defer func() {
		if recover() != nil {
			ok = false
		}
	}()
	var header [4]byte
	for {
		_, err := io.ReadFull(input, header[:])
		if err == io.EOF {
			return true
		}
		if err != nil {
			return false
		}
		length := binary.BigEndian.Uint32(header[:])
		if length == 0 || length > core.MaxTransformInput || !oneFrame(input, output, int(length)) {
			return false
		}
	}
}

func oneFrame(input io.Reader, output io.Writer, length int) bool {
	request := make([]byte, length)
	defer clear(request)
	if _, err := io.ReadFull(input, request); err != nil {
		return false
	}
	result, ok := core.Transform(request)
	defer clear(result)
	if !ok || len(result) == 0 || len(result) > core.MaxTransformOutput {
		return false
	}
	var head [4]byte
	binary.BigEndian.PutUint32(head[:], uint32(len(result)))
	if n, err := output.Write(head[:]); err != nil || n != len(head) {
		return false
	}
	n, err := output.Write(result)
	return err == nil && n == len(result)
}

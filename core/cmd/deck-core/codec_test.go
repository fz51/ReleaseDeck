package main

import (
	"bytes"
	"encoding/binary"
	"io"
	"testing"
)

func sized(body []byte) []byte {
	return append(binary.BigEndian.AppendUint32(nil, uint32(len(body))), body...)
}
func TestCodecWorkerBoundaries(t *testing.T) {
	plain := bytes.Repeat([]byte{0x65}, 65536)
	seal := append([]byte("RDC1\x01"), make([]byte, 56)...)
	var reply bytes.Buffer
	if !runCodec(bytes.NewReader(sized(append(seal, plain...))), &reply) || reply.Len() != 65556 {
		t.Fatal("frame")
	}
	packet := append([]byte("RDC1\x02"), make([]byte, 56)...)
	packet = sized(append(packet, reply.Bytes()[4:]...))
	reply.Reset()
	joined := append(bytes.Clone(packet), packet...)
	if !runCodec(bytes.NewReader(joined), &reply) || !bytes.Equal(reply.Bytes(), bytes.Repeat(sized(plain), 2)) {
		t.Fatal("repeated frames")
	}
	packet[len(packet)-1] ^= 1
	reply.Reset()
	if runCodec(bytes.NewReader(append(packet, joined...)), &reply) || reply.Len() != 0 {
		t.Fatal("continued after authentication failure")
	}
}

type shortCodecWriter struct{}

func (shortCodecWriter) Write(p []byte) (int, error) { return len(p) - 1, nil }
func TestCodecStopsOnTruncationAndOutputErrors(t *testing.T) {
	good := sized(append([]byte("RDC1\x01"), make([]byte, 57)...))
	for _, bad := range [][]byte{good[:2], good[:5], good[:len(good)-1], {0, 0, 0, 0}, {255, 255, 255, 255}, sized([]byte("unknown"))} {
		if runCodec(bytes.NewReader(bad), io.Discard) {
			t.Fatal("accepted invalid data")
		}
	}
	if runCodec(bytes.NewReader(good), shortCodecWriter{}) || runCodec(badInput{}, io.Discard) {
		t.Fatal("io")
	}
}

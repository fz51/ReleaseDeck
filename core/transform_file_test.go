package core

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"testing"
)

// Match the unsigned wire length even when the platform int is 32 bits.
func fileTestPacket(op byte, at int, total uint32, state, body []byte) []byte {
	packet := codecPacket(op, nil)
	binary.BigEndian.PutUint64(packet[53:61], uint64(total)<<32|uint64(at))
	packet = binary.BigEndian.AppendUint32(packet, uint32(at))
	packet = binary.BigEndian.AppendUint32(packet, total)
	return append(append(packet, state...), body...)
}
func TestTransformWholeFileHashesActualBytes(t *testing.T) {
	for _, n := range []int{1, 4095, 4096, 65535, 65536, 65537, 131072, 2*1024*1024 + 19} {
		src := make([]byte, n)
		for i := range src {
			src[i] = byte(i*17 + i/321)
		}
		state := make([]byte, 108)
		want := sha256.Sum256(src)
		for at := 0; at < n; at += 65536 {
			part := src[at:min(at+65536, n)]
			msg := fileTestPacket(4, at, uint32(n), state, part)
			result, ok := Transform(msg)
			if !ok {
				t.Fatal(n, at)
			}
			ref := append(bytes.Clone(msg[:codecBoxHeader]), part...)
			ref[4] = 1
			old, ok := Transform(ref)
			if !ok || !bytes.HasPrefix(result, old) {
				t.Fatal("wire format changed")
			}
			req := fileTestPacket(5, at, uint32(n), state, old)
			received, ok := Transform(req)
			if !ok || !bytes.HasPrefix(received, part) || !bytes.Equal(received[len(part):], result[len(old):]) {
				t.Fatal(n, at)
			}
			req[len(req)-1] ^= 1
			if reply, ok := Transform(req); ok || reply != nil {
				t.Fatal("digest leaked for failed open")
			}
			state = result[len(old):]
			if at+len(part) == n {
				if !bytes.Equal(state, want[:]) {
					t.Fatal("digest")
				}
			} else if len(state) != 108 || binary.BigEndian.Uint64(state[100:]) != uint64(at+len(part)) {
				t.Fatal("continuation")
			}
		}
	}
}
func TestTransformRejectsStaleCheckpointsAndWrongSlices(t *testing.T) {
	zeros := make([]byte, 108)
	initial := fileTestPacket(4, 0, 65537, zeros, make([]byte, 65536))
	encrypted, ok := Transform(initial)
	if !ok {
		t.Fatal("first")
	}
	state := encrypted[65536+16:]
	for _, bad := range [][]byte{
		fileTestPacket(4, 0, 2, state, []byte("ab")), fileTestPacket(4, 1, 2, zeros, []byte("a")),
		fileTestPacket(4, 65536, 65537, zeros, []byte("a")), fileTestPacket(4, 131072, 131073, state, []byte("b")),
		fileTestPacket(4, 0, 1<<31+1, zeros, make([]byte, 65536)), fileTestPacket(4, 0, 0, zeros, []byte{7}),
		fileTestPacket(4, 0, 1, zeros, []byte("ab")), fileTestPacket(4, 0, 2, zeros, []byte("a")),
		fileTestPacket(4, 65536, 65537, state, []byte("ab")), fileTestPacket(5, 0, 1, zeros, []byte("x")),
	} {
		if out, ok := Transform(bad); ok || out != nil {
			t.Fatal("accepted malformed checkpoint")
		}
	}
}

// BenchmarkFileFrame measures Transform and the caller's response wipe.
// Build and verify both requests outside the timed loops, using the actual
// first-frame checkpoint for the second (full-length, final) frame.
func BenchmarkFileFrame(b *testing.B) {
	const total = 2 * codecFrame
	src := make([]byte, total)
	for i := range src {
		src[i] = byte(i*31 + i/257)
	}
	want := sha256.Sum256(src)
	state := make([]byte, checkpointSize)
	for index, phase := range []string{"First", "Last"} {
		at := index * codecFrame
		plain := src[at : at+codecFrame]
		seal := fileTestPacket(codecFileSeal, at, total, state, plain)
		sealed, ok := Transform(seal)
		extra := checkpointSize
		if at+codecFrame == total {
			extra = sha256.Size
		}
		if !ok || len(sealed) != codecFrame+16+extra {
			b.Fatal("invalid seal fixture")
		}
		cipher, next := sealed[:codecFrame+16], sealed[codecFrame+16:]
		open := fileTestPacket(codecFileOpen, at, total, state, cipher)
		opened, ok := Transform(open)
		if !ok || len(opened) != codecFrame+extra || !bytes.Equal(opened[:codecFrame], plain) ||
			!bytes.Equal(opened[codecFrame:], next) {
			b.Fatal("invalid open fixture")
		}
		if index == 0 {
			copy(state, next)
		} else if !bytes.Equal(next, want[:]) {
			b.Fatal("incorrect final SHA-256")
		}
		clear(sealed)
		clear(opened)

		run := func(name string, request []byte, expected int) {
			b.Run(name+"/"+phase, func(b *testing.B) {
				b.ReportAllocs()
				b.SetBytes(codecFrame)
				for b.Loop() {
					out, ok := Transform(request)
					if !ok || len(out) != expected {
						b.Fatal("transform failed")
					}
					clear(out)
				}
			})
			clear(request)
		}
		run("Op4Seal", seal, codecFrame+16+extra)
		run("Op5Open", open, codecFrame+extra)
	}
}

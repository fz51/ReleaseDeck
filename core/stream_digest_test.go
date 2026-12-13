package core

import (
	"bytes"
	"crypto/sha256"
	"encoding"
	"encoding/binary"
	"testing"
)

// Build the wire image independently of the implementation's header constants.
func digestTestFrame(offset, total uint32, state, payload []byte) []byte {
	frame := binary.BigEndian.AppendUint32([]byte("RDC1\x06"), offset)
	frame = binary.BigEndian.AppendUint32(frame, total)
	frame = append(frame, state...)
	return append(frame, payload...)
}

func TestTransformStreamDigestByteOrderAndBounds(t *testing.T) {
	const window = 128 * 1024
	content := make([]byte, 16*window+19)
	for i := range content {
		// All byte values, with distinct data in adjacent windows.
		content[i] = byte(i*73 + i/257 + i/window*31)
	}
	for _, size := range []int{0, 1, 55, 56, 63, 64, 65, 65536, window - 1, window, window + 1, 2 * window, len(content)} {
		state := make([]byte, 108)
		reference := sha256.New()
		for start := 0; ; start += window {
			end := min(start+window, size)
			payload := content[start:end]
			frame := digestTestFrame(uint32(start), uint32(size), state, payload)
			original := bytes.Clone(frame)
			out, ok := Transform(frame)
			if !ok || !bytes.Equal(original, frame) {
				t.Fatalf("rejected valid input or modified it: size=%d offset=%d", size, start)
			}
			clear(frame)
			if end == size {
				want := sha256.Sum256(content[:size])
				if !bytes.Equal(out, want[:]) {
					t.Fatalf("incorrect final digest: size=%d offset=%d", size, start)
				}
				break
			}
			_, _ = reference.Write(payload)
			want, err := reference.(encoding.BinaryMarshaler).MarshalBinary()
			if err != nil || len(out) != 108 || !bytes.Equal(out, want) ||
				string(out[:4]) != "sha\x03" || !bytes.Equal(out[36:100], make([]byte, 64)) ||
				binary.BigEndian.Uint64(out[100:]) != uint64(end) {
				t.Fatalf("incorrect checkpoint: size=%d offset=%d", size, start)
			}
			state = out
		}
	}
}

func TestTransformStreamDigestRejectsMalformedFrames(t *testing.T) {
	const window = 128 * 1024
	zeros := make([]byte, 108)
	block := bytes.Repeat([]byte{0xa5}, window)
	first := digestTestFrame(0, window+1, zeros, block)
	state, ok := Transform(first)
	if !ok || len(state) != 108 {
		t.Fatal("missing checkpoint")
	}
	final := digestTestFrame(window, window+1, state, []byte{7})
	reject := func(frame []byte) {
		t.Helper()
		if out, ok := Transform(frame); ok || out != nil {
			t.Fatalf("malformed frame returned data or succeeded: length=%d", len(frame))
		}
	}
	for n := 0; n < len(final); n++ {
		reject(final[:n])
	}
	for _, bad := range [][]byte{
		digestTestFrame(0, 0, zeros, []byte{0}),
		digestTestFrame(0, 1, zeros, nil),
		digestTestFrame(0, window+1, zeros, block[:window-1]),
		digestTestFrame(0, window-1, zeros, block),
		digestTestFrame(0, window+1, zeros, append(bytes.Clone(block), 0)),
		digestTestFrame(0, 1<<31+1, zeros, block),
		digestTestFrame(0, ^uint32(0), zeros, block),
		digestTestFrame(window, 0, state, nil),
		digestTestFrame(window, window, state, nil),
		digestTestFrame(window, window-1, state, block),
		digestTestFrame(window, window+1, state, []byte{1, 2}),
		digestTestFrame(window, window+1, zeros, []byte{1}),
		digestTestFrame(2*window, 2*window+1, state, []byte{1}),
		digestTestFrame(0, 1, state, []byte{1}),
	} {
		reject(bad)
	}
	// Half a window is SHA-256 aligned and has a genuine Go checkpoint,
	// but is not a permitted offset on this protocol.
	half := sha256.New()
	_, _ = half.Write(block[:window/2])
	misaligned, err := half.(encoding.BinaryMarshaler).MarshalBinary()
	if err != nil {
		t.Fatal(err)
	}
	reject(digestTestFrame(window/2, window/2+1, misaligned, []byte{1}))
	for i := 0; i < 108; i++ {
		// Even the chaining words must be zero at offset zero.
		initial := digestTestFrame(0, 0, zeros, nil)
		initial[13+i] = 1
		reject(initial)
		// At a nonzero offset, corrupt each magic, scratch or length byte.
		if i < 4 || i >= 36 {
			bad := bytes.Clone(final)
			bad[13+i] ^= 1
			reject(bad)
		}
	}
	for i := 0; i < 4; i++ {
		bad := bytes.Clone(final)
		bad[i] ^= 1
		reject(bad)
	}
}

func TestTransformStreamDigestTwoGiBOffset(t *testing.T) {
	// Exercise unsigned 2 GiB length arithmetic without allocating a 2 GiB file.
	const window = 128 * 1024
	const total = 1 << 31
	payload := bytes.Repeat([]byte{0x7d}, window)
	state, ok := Transform(digestTestFrame(0, total, make([]byte, 108), payload))
	if !ok || len(state) != 108 {
		t.Fatal("2 GiB initial window rejected")
	}
	// Model the last two windows with an aligned synthetic prior byte count.
	binary.BigEndian.PutUint64(state[100:], total-2*window)
	reference := sha256.New()
	if err := reference.(encoding.BinaryUnmarshaler).UnmarshalBinary(state); err != nil {
		t.Fatal(err)
	}
	next, ok := Transform(digestTestFrame(total-2*window, total, state, payload))
	if !ok || len(next) != 108 || binary.BigEndian.Uint64(next[100:]) != total-window {
		t.Fatal("penultimate window did not advance to the expected byte count")
	}
	_, _ = reference.Write(payload)
	payload[0] ^= 1
	_, _ = reference.Write(payload)
	out, ok := Transform(digestTestFrame(total-window, total, next, payload))
	if !ok || !bytes.Equal(out, reference.Sum(nil)) {
		t.Fatal("wrong digest at the 2 GiB boundary")
	}
}

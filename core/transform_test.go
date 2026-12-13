package core

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"testing"
)

func codecPacket(op byte, data []byte) []byte {
	a := append([]byte("RDC1"), op)
	a = append(a, bytes.Repeat([]byte{1}, 32)...)
	a = append(a, bytes.Repeat([]byte{2}, 24)...)
	return append(a, data...)
}
func TestTransformNaClInterop(t *testing.T) {
	// Published C NaCl vector, x/crypto/nacl/secretbox TestSecretBox.
	expected, err := hex.DecodeString("8442bc313f4626f1359e3b50122b6ce6fe66ddfe7d39d14e637eb4fd5b45beadab55198df6ab5368439792a23c87db70acb6156dc5ef957ac04f6276cf6093b84be77ff0849cc33e34b7254d5a8f65ad")
	if err != nil {
		t.Fatal(err)
	}
	req := codecPacket(1, bytes.Repeat([]byte{3}, 64))
	original := bytes.Clone(req)
	cipher, ok := Transform(req)
	if !ok || !bytes.Equal(cipher, expected) || !bytes.Equal(req, original) {
		t.Fatal("incompatible seal or input modified")
	}
	plain, ok := Transform(codecPacket(2, cipher))
	if !ok || !bytes.Equal(plain, req[codecBoxHeader:]) {
		t.Fatal("incompatible open")
	}
}
func TestTransformAuthenticationFailureIsEmpty(t *testing.T) {
	for _, n := range []int{1, 4095, 4096, 4097, 65535, 65536} {
		packet := codecPacket(1, bytes.Repeat([]byte{0x67}, n))
		binary.BigEndian.PutUint64(packet[53:61], uint64(n))
		cipher, ok := Transform(packet)
		if !ok || len(cipher) != n+16 {
			t.Fatal(n)
		}
		req := append(bytes.Clone(packet[:codecBoxHeader]), cipher...)
		req[4] = 2
		for _, offset := range []int{5, 36, 37, 60, 61, 76, 77, len(req) - 1} {
			req[offset] ^= 1
			if result, ok := Transform(req); ok || result != nil {
				t.Fatal(n, offset)
			}
			req[offset] ^= 1
		}
		if data, ok := Transform(req); !ok || !bytes.Equal(data, packet[61:]) {
			t.Fatal(n)
		}
	}
}
func TestTransformRejectsInvalidRequests(t *testing.T) {
	for _, in := range [][]byte{nil, []byte("RDC1"), codecPacket(0, []byte{1}), codecPacket(4, []byte{1}), codecPacket(1, nil), codecPacket(1, make([]byte, 65537)), codecPacket(2, make([]byte, 16)), codecPacket(2, make([]byte, 65553)), codecPacket(3, nil)[:37], codecPacket(3, make([]byte, MaxTransformInput)), make([]byte, 77)} {
		if resp, ok := Transform(in); ok || resp != nil {
			t.Fatal(len(in))
		}
	}
}
func TestTransformSegmentMatch(t *testing.T) {
	for _, n := range []int{1, 65535, 65537, 2 * 1024 * 1024} {
		content := bytes.Repeat([]byte{0xa5}, n)
		sum := sha256.Sum256(content)
		req := append(append([]byte("RDC1\x03"), sum[:]...), content...)
		if got, ok := Transform(req); !ok || !bytes.Equal(got, []byte{1}) {
			t.Fatal(n)
		}
		req[len(req)-1] ^= 1
		if got, ok := Transform(req); !ok || !bytes.Equal(got, []byte{0}) {
			t.Fatal(n)
		}
	}
}

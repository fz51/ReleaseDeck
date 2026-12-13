package releaseformat

import (
	"bytes"
	"testing"
)

func TestPayloadGoldenVector(t *testing.T) {
	var digest [32]byte
	for i := range digest {
		digest[i] = byte(i)
	}
	want := "fz51/ReleaseDeck/windows-x64/v1\nv0.1.0-preview-4\nReleaseDeck-windows-x64.zip\n123\n000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f\n"
	if got := Payload("v0.1.0-preview-4", 123, digest); string(got) != want {
		t.Fatalf("payload format changed: %q", got)
	}
	if bytes.Equal(Payload("v0.1.0-preview.4", 123, digest), Payload("v0.1.0-preview-4", 123, digest)) {
		t.Fatal("normalized signed tag")
	}
}

func TestReleaseTags(t *testing.T) {
	for _, tag := range []string{"v0.1.0-preview-4", "v0.1.0-preview.4", "v1.2.3", "v0.0.0", "v999999999.0.0"} {
		if !ValidTag(tag) {
			t.Fatalf("rejected %q", tag)
		}
	}
	for _, tag := range []string{"0.1.0", "v01.2.3", "v0.1.0-preview-0", "v0.1.0-preview-04", "v0.1.0-preview4", "v0.1.0-beta.1", "v0.1.0\n", "v1000000000.0.0"} {
		if ValidTag(tag) {
			t.Fatalf("accepted %q", tag)
		}
	}
}

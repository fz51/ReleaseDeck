//go:build acceptance

package main

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"testing"
)

func TestAcceptanceKeyOnlyEnablesTwoIsolatedTags(t *testing.T) {
	beforeTag, beforeKey := currentTag, testPublicKey
	defer func() { currentTag, testPublicKey = beforeTag, beforeKey }()
	public, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	clear(private)
	testPublicKey = base64.StdEncoding.EncodeToString(public)
	for _, tag := range []string{"v0.1.0-preview-401", "v0.1.0-preview-402"} {
		currentTag = tag
		if !bytes.Equal(pinnedKey(), public) {
			t.Fatal("acceptance tag disabled")
		}
	}
	for _, tag := range []string{"", "v0.1.0-preview.401", "v0.1.0-preview-400", "v0.1.0-preview-403", "v0.1.0"} {
		currentTag = tag
		if len(pinnedKey()) != 0 {
			t.Fatal("test key enabled outside isolated tags")
		}
	}
	currentTag = "v0.1.0-preview-401"
	for _, key := range []string{"", "invalid", base64.StdEncoding.EncodeToString(make([]byte, 32))} {
		testPublicKey = key
		if len(pinnedKey()) != 0 {
			t.Fatal("invalid acceptance key enabled")
		}
	}
}

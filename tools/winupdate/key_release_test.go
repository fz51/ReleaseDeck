//go:build !acceptance

package main

import "testing"

func TestNormalBuildCannotEnableAcceptanceKey(t *testing.T) {
	before := currentTag
	defer func() { currentTag = before }()
	for _, tag := range []string{"", "v0.1.0-preview-401", "v0.1.0-preview-402", "v0.1.0"} {
		currentTag = tag
		if len(pinnedKey()) != 0 {
			t.Fatal("default build enabled installation")
		}
	}
}

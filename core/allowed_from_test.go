package core

import (
	"crypto/sha256"
	"fmt"
	"strings"
	"testing"
)

func TestBundleUpgradeOrigins(t *testing.T) {
	versions := []string{"v1", "V1", "1", "v1.2_RC-9", strings.Repeat("A", 64)}
	for len(versions) < 16 {
		versions = append(versions, fmt.Sprintf("r%d", len(versions)))
	}
	all := `["` + strings.Join(versions, `","`) + `"]`
	for name, header := range map[string]string{
		"legacy":      probeManifest,
		"second only": `{"schema":2,"items":[{"size":1},{"size":3,"template":"static","allowedFrom":["v1"]}]}`,
		"first only":  `{"schema":2,"items":[{"size":1,"allowedFrom":` + all + `},{"size":3}]}`,
		"independent": `{"schema":2,"items":[{"size":1,"allowedFrom":["v1"]},{"size":3,"allowedFrom":["v1","v2"]}]}`,
	} {
		t.Run(name, func(t *testing.T) {
			_, req := envelope(t, header, []byte("abcd"))
			got := runEnvelope(t, req, true)
			if got["manifest"] != req["manifest"] || fmt.Sprint(got["sha256"]) != fmt.Sprintf("[%x %x]", sha256.Sum256([]byte("a")), sha256.Sum256([]byte("bcd"))) {
				t.Fatal("incorrect manifest or payload hashes")
			}
		})
	}
}

func TestBundleRejectsAmbiguousUpgradeOrigins(t *testing.T) {
	for name, header := range map[string]string{
		"old schema":        `{"schema":1,"items":[{"size":1,"allowedFrom":["v1"]},{"size":3}]}`,
		"old schema null":   `{"schema":1,"items":[{"size":1},{"size":3,"allowedFrom":null}]}`,
		"top level":         `{"schema":1,"allowedFrom":["v1"],"items":[{"size":1},{"size":3}]}`,
		"missing":           `{"schema":2,"items":[{"size":1},{"size":3}]}`,
		"unsupported":       `{"schema":3,"items":[{"size":1,"allowedFrom":["v1"]},{"size":3}]}`,
		"float":             `{"schema":2.0,"items":[{"size":1,"allowedFrom":["v1"]},{"size":3}]}`,
		"duplicate":         `{"schema":2,"items":[{"size":1},{"size":3,"allowedFrom":["v1"],"allowedFrom":["v2"]}]}`,
		"escaped duplicate": `{"schema":2,"items":[{"size":1},{"size":3,"allowedFrom":["v1"],"allowed\u0046rom":["v2"]}]}`,
	} {
		t.Run(name, func(t *testing.T) {
			_, req := envelope(t, header, []byte("abcd"))
			runEnvelope(t, req, false)
		})
	}
}

func TestBundleRejectsMalformedUpgradeVersions(t *testing.T) {
	versions := make([]string, 17)
	for i := range versions {
		versions[i] = fmt.Sprintf("v%d", i)
	}
	for i, raw := range []string{
		`null`, `[]`, `"v1"`, `{"v1":true}`, `[1]`, `[true]`, `[null]`, `[["v1"]]`, `["v1", null]`,
		`["v1","v1"]`, `["v1","\u00761"]`, `[""]`, `[" v1"]`, `["v1\n"]`, `["Vé"]`, `["v1/v2"]`,
		`[".v1"]`, `["_v1"]`, `["-v1"]`, `["v1..2"]`, `["v1+"]`, `["` + strings.Repeat("v", 65) + `"]`,
		`["` + strings.Join(versions, `","`) + `"]`,
	} {
		t.Run(fmt.Sprint(i), func(t *testing.T) {
			header := `{"schema":2,"items":[{"size":1,"allowedFrom":["v1"]},{"size":3,"allowedFrom":` + raw + `}]}`
			_, req := envelope(t, header, []byte("abcd"))
			runEnvelope(t, req, false)
		})
	}
}

func TestBundleUpgradeOriginsBoundToDigestAndSizes(t *testing.T) {
	header := `{"schema":2,"items":[{"size":1,"allowedFrom":["v1"]},{"size":3}]}`
	_, approved := envelope(t, header, []byte("abcd"))
	// Even a newly sealed package with identical lengths and payload cannot
	// substitute a different upgrade origin under the approved manifest.
	_, modified := envelope(t, strings.Replace(header, "v1", "v2", 1), []byte("abcd"))
	modified["manifest"] = approved["manifest"]
	runEnvelope(t, modified, false)
	approved["sizes"] = []int{2, 2}
	runEnvelope(t, approved, false)
}

package core

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"io"
	"os"
	"strings"
)

const maxBundleManifest = 256 * 1024
const bundlePrefix = 40
const maxBundleSize = maxBatchSize + maxBundleManifest + bundlePrefix

// bundle verifies the envelope against the independently loaded canonical
// manifest. It reports observed hashes in manifest order, never extracts any
// path from the package, and does not itself grant permission to deploy.
func bundleRequest(fields map[string]json.RawMessage) []byte {
	var path, expected string
	var raw []json.RawMessage
	size, err := strictInt(fields["size"])
	if len(fields) != 6 || err != nil || size <= bundlePrefix || size > maxBundleSize ||
		json.Unmarshal(fields["path"], &path) != nil || !validHashPath(path) ||
		json.Unmarshal(fields["manifest"], &expected) != nil || len(expected) != 64 || strings.ToLower(expected) != expected ||
		json.Unmarshal(fields["sizes"], &raw) != nil || len(raw) < 1 || len(raw) > maxBatchItems {
		return failure("invalid")
	}
	if _, err := hex.DecodeString(expected); err != nil {
		return failure("invalid")
	}
	var total int64
	sizes := make([]int64, len(raw))
	for i, r := range raw {
		n, err := strictInt(r)
		if err != nil || n < 1 || n > maxHashSize || total > maxBatchSize-n {
			return failure("invalid")
		}
		total += n
		sizes[i] = n
	}
	header := size - bundlePrefix - total
	if header < 1 || header > maxBundleManifest {
		return failure("changed")
	}
	var sums []string
	_, code := checkedFileLimit(path, size, maxBundleSize, func(file *os.File, before os.FileInfo, want int64, source io.Reader) (string, string) {
		result := checkedRead(file, before, want, source, func(r io.Reader) (int64, error) {
			var n int64
			var err error
			sums, n, err = readBundle(r, int(header), expected, sizes)
			return n, err
		})
		return "", result
	})
	if code != "" {
		return failure(code)
	}
	if len(sums) != len(sizes) {
		return failure("changed")
	}
	reply, err := json.Marshal(struct {
		V        int      `json:"v"`
		OK       bool     `json:"ok"`
		Manifest string   `json:"manifest"`
		Sizes    []int64  `json:"sizes"`
		SHA256   []string `json:"sha256"`
	}{1, true, expected, sizes, sums})
	if err != nil || len(reply) > maxRequest {
		return failure("internal")
	}
	return reply
}

// A short read or identity mismatch returns no hashes and a byte count which
// cannot equal the expected size. Preserve actual I/O errors separately.
func readBundle(r io.Reader, headerLen int, expected string, sizes []int64) ([]string, int64, error) {
	prefix := make([]byte, bundlePrefix+headerLen)
	if _, err := io.ReadFull(r, prefix); err != nil {
		if err == io.EOF || err == io.ErrUnexpectedEOF {
			return nil, 0, nil
		}
		return nil, 0, err
	}
	header := prefix[bundlePrefix:]
	stamp := sha256.Sum256(header)
	if string(prefix[:4]) != "RDB1" || int(binary.BigEndian.Uint32(prefix[4:8])) != headerLen ||
		!bytes.Equal(prefix[8:bundlePrefix], stamp[:]) || hex.EncodeToString(stamp[:]) != expected {
		return nil, 0, nil
	}
	// Dart has already validated the entire canonical manifest. Still bind every
	// requested byte boundary here to prevent a split at a different position.
	data, err := decodeBoundedObject(header, maxBundleManifest)
	schema := string(data["schema"])
	if err != nil || (schema != "1" && schema != "2") || data["allowedFrom"] != nil {
		return nil, 0, nil
	}
	var items []map[string]json.RawMessage
	if json.Unmarshal(data["items"], &items) != nil || len(items) != len(sizes) {
		return nil, 0, nil
	}
	// Upgrade origins are per service. Schema 1 cannot carry a restriction,
	// and schema 2 must have at least one, even in a mixed manifest.
	restricted := false
	for i, item := range items {
		n, err := strictInt(item["size"])
		if err != nil || n != sizes[i] {
			return nil, 0, nil
		}
		if versions, ok := item["allowedFrom"]; ok {
			if schema != "2" || !validAllowedFrom(versions) {
				return nil, 0, nil
			}
			restricted = true
		}
	}
	if schema == "2" && !restricted {
		return nil, 0, nil
	}
	sums := make([]string, len(sizes))
	count := int64(len(prefix))
	buf := make([]byte, 64*1024)
	for i, size := range sizes {
		h := sha256.New()
		n, err := io.CopyBuffer(h, io.LimitReader(r, size), buf)
		if err != nil || n != size {
			return nil, 0, err
		}
		sums[i] = hex.EncodeToString(h.Sum(nil))
		count += n
	}
	if n, err := io.ReadFull(r, buf[:1]); n != 0 || err != io.EOF {
		return nil, 0, err
	}
	return sums, count, nil
}

// The enclosing decodeBoundedObject already rejects duplicate keys and
// malformed JSON. Stop at the 17th entry without allocating a large slice.
func validAllowedFrom(raw json.RawMessage) bool {
	d := json.NewDecoder(bytes.NewReader(raw))
	if start, err := d.Token(); err != nil || start != json.Delim('[') {
		return false
	}
	seen := make(map[string]bool)
	for d.More() {
		var version string
		if len(seen) >= 16 || d.Decode(&version) != nil || !validBundleVersion(version) || seen[version] {
			return false
		}
		seen[version] = true
	}
	end, err := d.Token()
	return len(seen) > 0 && err == nil && end == json.Delim(']')
}

// Keep the same ASCII grammar as _version in lib/release_manifest.dart.
func validBundleVersion(version string) bool {
	if len(version) < 1 || len(version) > 64 || strings.Contains(version, "..") {
		return false
	}
	for i, c := range version {
		alnum := c >= '0' && c <= '9' || c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z'
		if !alnum && (i == 0 || c != '.' && c != '_' && c != '-') {
			return false
		}
	}
	return true
}

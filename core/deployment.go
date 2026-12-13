package core

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"os"
)

// Keep format failures separate from file acquisition failures. A modified ZIP
// may have BOTH a wrong digest and a broken directory. Clients compare all
// digests first; they must never publish a partial result or rely on filenames.
type archiveInspection struct {
	ExpandedBytes int64  `json:"expandedBytes"`
	Files         int    `json:"files"`
	Problem       string `json:"problem"`
}

// hashBatch deduplicates each (path,size) before dispatching a job. This index
// is frozen before the first worker starts, so each pointer has one writer.
type archiveIndex map[batchKey]*archiveInspection

func parseDeployment(paths []string, sizes []int64, raw json.RawMessage) (archiveIndex, []*archiveInspection, bool) {
	var flags []json.RawMessage
	if json.Unmarshal(raw, &flags) != nil || len(flags) != len(paths) {
		return nil, nil, false
	}
	index := make(archiveIndex)
	results := make([]*archiveInspection, len(paths))
	for i, flag := range flags {
		switch string(flag) {
		case "false":
			continue
		case "true":
			key := batchKey{paths[i], sizes[i]}
			if index[key] == nil {
				index[key] = new(archiveInspection)
			}
			results[i] = index[key]
		default:
			return nil, nil, false
		}
	}
	return index, results, true
}

func (index archiveIndex) hash(path string, size int64) (string, string) {
	info := index[batchKey{path, size}]
	if info == nil {
		return hashFile(path, size)
	}
	// Inspect on the very same handle between change-token checks. ReaderAt
	// does not alter the stream position, and no ZIP member is written to disk.
	return checkedHashFile(path, size, func(file *os.File, before os.FileInfo, want int64, source io.Reader) (string, string) {
		h := sha256.New()
		code := checkedRead(file, before, want, source, func(r io.Reader) (int64, error) {
			n, err := io.CopyBuffer(h, r, make([]byte, 64*1024))
			if err == nil && n == want {
				info.ExpandedBytes, info.Files, info.Problem = inspectDeploymentZip(file, want)
			}
			return n, err
		})
		if code != "" {
			return "", code
		}
		return hex.EncodeToString(h.Sum(nil)), ""
	})
}

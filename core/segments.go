package core

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"hash"
	"io"
	"os"
	"strings"
)

const segmentSize int64 = 2 * 1024 * 1024

func segmentsRequest(fields map[string]json.RawMessage) []byte {
	path, size, code := parseHashFields(fields, 1)
	if code != "" {
		return failure(code)
	}
	digest, segments, code := segmentsFile(path, size)
	if code != "" {
		return failure(code)
	}
	return encodeSegmentsResponse(digest, size, segments)
}

func encodeSegmentsResponse(digest string, size int64, segments []byte) []byte {
	if size < 1 || size > maxHashSize || len(digest) != sha256.Size*2 ||
		digest != strings.ToLower(digest) ||
		int64(len(segments)) != ((size-1)/segmentSize+1)*sha256.Size {
		return failure("internal")
	}
	if _, err := hex.DecodeString(digest); err != nil {
		return failure("internal")
	}
	result, err := json.Marshal(struct {
		V        int    `json:"v"`
		OK       bool   `json:"ok"`
		SHA256   string `json:"sha256"`
		Size     int64  `json:"size"`
		Segments string `json:"segments"`
	}{1, true, digest, size, base64.StdEncoding.EncodeToString(segments)})
	if err != nil || len(result) >= maxRequest {
		return failure("internal")
	}
	return result
}

func segmentsFile(path string, want int64) (string, []byte, string) {
	if !validHashPath(path) || want < 1 || want > maxHashSize {
		return "", nil, "invalid"
	}
	var segments []byte
	digest, code := checkedHashFile(path, want,
		func(file *os.File, before os.FileInfo, size int64, source io.Reader) (string, string) {
			sum, raw, code := segmentsStream(file, before, size, source)
			if code == "" {
				segments = raw
			}
			return sum, code
		})
	if code != "" {
		return "", nil, code
	}
	return digest, segments, ""
}

// segmentAccumulator retains hash state and at most 1024 raw 32-byte digests;
// it never buffers an entire segment or the file. Reader boundaries are ignored.
type segmentAccumulator struct {
	current hash.Hash
	used    int64
	raw     []byte
}

func (s *segmentAccumulator) Write(data []byte) (int, error) {
	written := len(data)
	for len(data) > 0 {
		take := len(data)
		if int64(take) > segmentSize-s.used {
			take = int(segmentSize - s.used)
		}
		_, _ = s.current.Write(data[:take])
		s.used += int64(take)
		data = data[take:]
		if s.used == segmentSize {
			s.raw = s.current.Sum(s.raw)
			s.current.Reset()
			s.used = 0
		}
	}
	return written, nil
}

func segmentsStream(file *os.File, before os.FileInfo, want int64, source io.Reader) (string, []byte, string) {
	if want < 1 || want > maxHashSize {
		return "", nil, "invalid"
	}
	whole := sha256.New()
	segments := &segmentAccumulator{current: sha256.New(),
		raw: make([]byte, 0, int(((want-1)/segmentSize+1)*sha256.Size))}
	if code := checkedHashStream(file, before, want, source, io.MultiWriter(whole, segments)); code != "" {
		return "", nil, code
	}
	if segments.used > 0 {
		segments.raw = segments.current.Sum(segments.raw)
	}
	if int64(len(segments.raw)) != ((want-1)/segmentSize+1)*sha256.Size {
		return "", nil, "internal"
	}
	return hex.EncodeToString(whole.Sum(nil)), segments.raw, ""
}

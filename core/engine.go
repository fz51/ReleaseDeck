// Package core implements a bounded, local-only JSON request engine.
package core

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"strconv"
	"unicode/utf8"
)

const maxRequest = 64 * 1024

func failure(code string) []byte {
	switch code {
	case "invalid", "unavailable", "changed", "internal":
	default:
		code = "internal"
	}
	return []byte(`{"v":1,"ok":false,"error":"` + code + `"}`)
}

// Handle accepts one versioned request. Errors are deliberately path-free.
func Handle(request []byte) (response []byte) {
	defer func() {
		if recover() != nil {
			response = failure("internal")
		}
	}()
	fields, err := decodeObject(request)
	if err != nil {
		return failure("invalid")
	}
	version, err := strictInt(fields["v"])
	if err != nil || version != 1 {
		return failure("invalid")
	}
	var op string
	if json.Unmarshal(fields["op"], &op) != nil {
		return failure("invalid")
	}
	switch op {
	case "sha256":
		return hashRequest(fields)
	case "bundle":
		return bundleRequest(fields)
	case "batch", "deployment":
		return batchRequest(fields, op == "deployment")
	case "segments":
		return segmentsRequest(fields)
	case "jar":
		return jarRequest(fields)
	case "lines":
		return linesRequest(fields)
	case "storage":
		return storageRequest(fields)
	case "plan":
		return plan(request)
	default:
		return failure("invalid")
	}
}

// decodeObject rejects ambiguity before operation-specific field validation.
// In particular encoding/json alone accepts duplicate keys and invalid Unicode.
func decodeObject(request []byte) (map[string]json.RawMessage, error) {
	return decodeBoundedObject(request, maxRequest)
}

func decodeBoundedObject(request []byte, limit int) (map[string]json.RawMessage, error) {
	if len(request) == 0 || len(request) > limit || !utf8.Valid(request) ||
		!json.Valid(request) || !validEscapes(request) {
		return nil, errors.New("invalid")
	}
	decoder := json.NewDecoder(bytes.NewReader(request))
	decoder.UseNumber()
	if err := walkJSON(decoder, 0, true); err != nil {
		return nil, err
	}
	if _, err := decoder.Token(); err != io.EOF {
		return nil, errors.New("invalid")
	}
	var fields map[string]json.RawMessage
	if json.Unmarshal(request, &fields) != nil || fields == nil {
		return nil, errors.New("invalid")
	}
	return fields, nil
}

func walkJSON(decoder *json.Decoder, depth int, object bool) error {
	if depth > 64 {
		return errors.New("invalid")
	}
	token, err := decoder.Token()
	if err != nil {
		return err
	}
	delim, composite := token.(json.Delim)
	if object && (!composite || delim != '{') {
		return errors.New("invalid")
	}
	if !composite {
		return nil
	}
	switch delim {
	case '{':
		seen := make(map[string]bool)
		for decoder.More() {
			key, err := decoder.Token()
			if err != nil {
				return err
			}
			text, ok := key.(string)
			if !ok || seen[text] {
				return errors.New("invalid")
			}
			seen[text] = true
			if err := walkJSON(decoder, depth+1, false); err != nil {
				return err
			}
		}
		end, err := decoder.Token()
		if err != nil || end != json.Delim('}') {
			return errors.New("invalid")
		}
	case '[':
		for decoder.More() {
			if err := walkJSON(decoder, depth+1, false); err != nil {
				return err
			}
		}
		end, err := decoder.Token()
		if err != nil || end != json.Delim(']') {
			return errors.New("invalid")
		}
	default:
		return errors.New("invalid")
	}
	return nil
}

func strictInt(raw json.RawMessage) (int64, error) {
	if len(raw) == 0 {
		return 0, errors.New("invalid")
	}
	start := 0
	if raw[0] == '-' {
		start = 1
	}
	if start == len(raw) || (raw[start] == '0' && len(raw) != 1) {
		return 0, errors.New("invalid")
	}
	for _, char := range raw[start:] {
		if char < '0' || char > '9' {
			return 0, errors.New("invalid")
		}
	}
	return strconv.ParseInt(string(raw), 10, 64)
}

func hex4(raw []byte) (uint16, bool) {
	if len(raw) < 4 {
		return 0, false
	}
	var value uint16
	for _, c := range raw[:4] {
		value <<= 4
		switch {
		case c >= '0' && c <= '9':
			value |= uint16(c - '0')
		case c >= 'a' && c <= 'f':
			value |= uint16(c - 'a' + 10)
		case c >= 'A' && c <= 'F':
			value |= uint16(c - 'A' + 10)
		default:
			return 0, false
		}
	}
	return value, true
}

func validEscapes(raw []byte) bool {
	quoted := false
	for i := 0; i < len(raw); i++ {
		if raw[i] == '"' {
			quoted = !quoted
			continue
		}
		if !quoted || raw[i] != '\\' {
			continue
		}
		i++
		if i >= len(raw) {
			return false
		}
		if raw[i] != 'u' {
			continue
		}
		value, ok := hex4(raw[i+1:])
		if !ok {
			return false
		}
		i += 4
		if value >= 0xdc00 && value <= 0xdfff {
			return false
		}
		if value >= 0xd800 && value <= 0xdbff {
			if i+6 >= len(raw) || raw[i+1] != '\\' || raw[i+2] != 'u' {
				return false
			}
			low, ok := hex4(raw[i+3:])
			if !ok || low < 0xdc00 || low > 0xdfff {
				return false
			}
			i += 6
		}
	}
	return !quoted
}

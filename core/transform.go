// Package core processes one bounded local request at a time.
package core

import (
	"bytes"
	"crypto/sha256"
	"crypto/subtle"
	"encoding"
	"encoding/binary"

	"golang.org/x/crypto/nacl/secretbox"
)

const (
	codecFileSeal      = 4
	codecFileOpen      = 5
	checkpointSize     = 108
	codecSeal          = 1
	codecOpen          = 2
	codecMatch         = 3
	codecFrame         = 64 * 1024
	codecBoxHeader     = 5 + 32 + 24
	codecCheckHeader   = 5 + sha256.Size
	MaxTransformInput  = codecCheckHeader + 2*1024*1024
	MaxTransformOutput = codecFrame + secretbox.Overhead + checkpointSize
)

// Transform is separate from the public JSON handler. It never reads a file,
// opens a network connection, persists key material or reuses a session.
// The caller owns and clears input and output. The paired transport is
// responsible for the unique direction + counter nonce of every data frame.
func Transform(in []byte) ([]byte, bool) {
	if len(in) <= codecCheckHeader || len(in) > MaxTransformInput || string(in[:4]) != "RDC1" {
		return nil, false
	}
	if in[4] == codecMatch {
		actual := sha256.Sum256(in[codecCheckHeader:])
		return []byte{byte(subtle.ConstantTimeCompare(actual[:], in[5:codecCheckHeader]))}, true
	}
	if in[4] == codecStreamDigest {
		return streamDigest(in)
	}
	if in[4] == codecFileSeal || in[4] == codecFileOpen {
		return fileFrame(in)
	}
	if len(in) <= codecBoxHeader || len(in) > codecBoxHeader+codecFrame+secretbox.Overhead {
		return nil, false
	}
	key := (*[32]byte)(in[5:37])
	nonce := (*[24]byte)(in[37:codecBoxHeader])
	payload := in[codecBoxHeader:]
	switch in[4] {
	case codecSeal:
		if len(payload) <= codecFrame {
			return secretbox.Seal(nil, payload, nonce, key), true
		}
	case codecOpen:
		if len(payload) > secretbox.Overhead {
			return secretbox.Open(nil, payload, nonce, key)
		}
	}
	return nil, false
}

// 每次只携带这件文件的摘要续算状态。非尾帧都是完整的 SHA-256 块，
// 不把部分明文、状态或密钥写到磁盘或发给网络对端。
// 这里与真实 seal/open 使用同一份明文；认证失败时不能推进收件摘要。
func fileFrame(in []byte) ([]byte, bool) {
	const header = codecBoxHeader + 8 + checkpointSize
	if len(in) <= header || len(in) > header+codecFrame+secretbox.Overhead {
		return nil, false
	}
	at := binary.BigEndian.Uint32(in[codecBoxHeader:])
	total := binary.BigEndian.Uint32(in[codecBoxHeader+4:])
	if total == 0 || total > 1<<31 || at >= total || at%codecFrame != 0 {
		return nil, false
	}
	n := int(min(total-at, codecFrame))
	last := total-at <= codecFrame
	checkpoint := in[codecBoxHeader+8 : header]
	digest := sha256.New()
	if at == 0 {
		var zero [checkpointSize]byte
		if !bytes.Equal(checkpoint, zero[:]) {
			return nil, false
		}
	} else {
		restore, ok := digest.(encoding.BinaryUnmarshaler)
		if !ok || binary.BigEndian.Uint64(checkpoint[checkpointSize-8:]) != uint64(at) || restore.UnmarshalBinary(checkpoint) != nil {
			return nil, false
		}
	}
	key := (*[32]byte)(in[5:37])
	nonce := (*[24]byte)(in[37:codecBoxHeader])
	payload := in[header:]
	// Reserve the digest suffix in the authenticated frame itself. Appending
	// must not leave a second, uncleared copy of the plaintext on the heap.
	tail := checkpointSize
	if last {
		tail = sha256.Size
	}
	var out, plain []byte
	if in[4] == codecFileSeal {
		if len(payload) != n {
			return nil, false
		}
		plain = payload
		out = secretbox.Seal(make([]byte, 0, n+secretbox.Overhead+tail), plain, nonce, key)
	} else {
		if len(payload) != n+secretbox.Overhead {
			return nil, false
		}
		var ok bool
		out, ok = secretbox.Open(make([]byte, 0, n+tail), payload, nonce, key)
		if !ok {
			return nil, false
		}
		plain = out
	}
	_, _ = digest.Write(plain)
	if last {
		return digest.Sum(out), true
	}
	save, ok := digest.(encoding.BinaryMarshaler)
	if ok {
		state, err := save.MarshalBinary()
		if err == nil && len(state) == checkpointSize {
			defer clear(state)
			return append(out, state...), true
		}
	}
	clear(out)
	return nil, false
}

package core

import (
	"bytes"
	"crypto/sha256"
	"encoding"
	"encoding/binary"
)

const (
	codecStreamDigest  = 6
	streamDigestWindow = 128 * 1024
	streamDigestHeader = 5 + 4 + 4 + checkpointSize
)

// SHA-256 的 Go 二进制状态依次为魔数、8 个链接字、未完成的块和字节计数。
// 每个非尾窗口都是完整块，缓冲区必须全零，不能接受或返回夹带的原文。
// 这仅验证本机续算状态的结构，文件身份及内容一致性由调用方另行核对。
func validStreamCheckpoint(state []byte, offset uint32) bool {
	const magic = "sha\x03"
	const block = len(magic) + sha256.Size
	const count = block + sha256.BlockSize
	var zero [sha256.BlockSize]byte
	return len(state) == checkpointSize &&
		string(state[:len(magic)]) == magic &&
		bytes.Equal(state[block:count], zero[:]) &&
		binary.BigEndian.Uint64(state[count:]) == uint64(offset)
}

// streamDigest 只接收一个无密钥的本机窗口，不与直传的 seal/open 共享会话。
// 除空文件外不接受额外的空尾帧，恰好满一个窗口时直接返回最终摘要。
func streamDigest(in []byte) ([]byte, bool) {
	if len(in) < streamDigestHeader || len(in) > streamDigestHeader+streamDigestWindow {
		return nil, false
	}
	offset := binary.BigEndian.Uint32(in[5:9])
	total := binary.BigEndian.Uint32(in[9:13])
	if total > 1<<31 || offset%streamDigestWindow != 0 || offset > total || (offset == total && total != 0) {
		return nil, false
	}
	state, payload := in[13:streamDigestHeader], in[streamDigestHeader:]
	remaining := total - offset
	if len(payload) != int(min(remaining, streamDigestWindow)) {
		return nil, false
	}

	digest := sha256.New()
	if offset == 0 {
		var zero [checkpointSize]byte
		if !bytes.Equal(state, zero[:]) {
			return nil, false
		}
	} else {
		restore, ok := digest.(encoding.BinaryUnmarshaler)
		if !ok || !validStreamCheckpoint(state, offset) || restore.UnmarshalBinary(state) != nil {
			return nil, false
		}
	}
	_, _ = digest.Write(payload)
	if remaining <= streamDigestWindow {
		return digest.Sum(nil), true
	}
	save, ok := digest.(encoding.BinaryMarshaler)
	if !ok {
		return nil, false
	}
	next, err := save.MarshalBinary()
	if err != nil || !validStreamCheckpoint(next, offset+streamDigestWindow) {
		clear(next)
		return nil, false
	}
	return next, true
}

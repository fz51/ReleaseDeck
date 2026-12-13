package core

import (
	"bytes"
	"encoding/json"
)

const (
	maxLineCount = 4096
	maxLineID    = 8192
)

// 空数组有效，null 不能伪装成空数组。先检查长度，再逐项接受严格整数。
func parseLineIDs(raw json.RawMessage) ([]uint16, bool) {
	raw = bytes.TrimSpace(raw)
	if len(raw) == 0 || raw[0] != '[' {
		return nil, false
	}
	var values []json.RawMessage
	if json.Unmarshal(raw, &values) != nil || len(values) > maxLineCount {
		return nil, false
	}
	ids := make([]uint16, len(values))
	for i, value := range values {
		n, err := strictInt(value)
		if err != nil || n < 1 || n > maxLineID {
			return nil, false
		}
		ids[i] = uint16(n)
	}
	return ids, true
}

func linesRequest(fields map[string]json.RawMessage) []byte {
	if len(fields) != 4 {
		return failure("invalid")
	}
	for key := range fields {
		if key != "v" && key != "op" && key != "left" && key != "right" {
			return failure("invalid")
		}
	}
	left, leftOK := parseLineIDs(fields["left"])
	right, rightOK := parseLineIDs(fields["right"])
	if !leftOK || !rightOK {
		return failure("invalid")
	}
	response, err := json.Marshal(struct {
		V     int    `json:"v"`
		OK    bool   `json:"ok"`
		Steps []int8 `json:"steps"`
	}{1, true, lineSteps(left, right)})
	if err != nil || len(response) > maxRequest {
		return failure("internal")
	}
	return response
}

// 先固定相同前后缀，剩余部分求精确 LCS。这里只消费行 ID，不接触正文、
// 文件、网络或全局状态。两行 uint16 分数约 16 KiB，方向图每格两位，
// 最大 4096×4096 时为 4 MiB，不保存完整的整数分数矩阵。
func lineSteps(left, right []uint16) []int8 {
	steps := make([]int8, 0, len(left)+len(right))
	prefix := 0
	for prefix < len(left) && prefix < len(right) && left[prefix] == right[prefix] {
		steps = append(steps, 0)
		prefix++
	}
	left, right = left[prefix:], right[prefix:]
	suffix := 0
	for suffix < len(left) && suffix < len(right) && left[len(left)-1-suffix] == right[len(right)-1-suffix] {
		suffix++
	}
	left, right = left[:len(left)-suffix], right[:len(right)-suffix]
	n, m := len(left), len(right)
	if n != 0 && m != 0 {
		directions := make([]byte, (n*m+3)/4)
		next, row := make([]uint16, m+1), make([]uint16, m+1)
		for i := n - 1; i >= 0; i-- {
			for j := m - 1; j >= 0; j-- {
				cell := i*m + j
				var direction byte
				if left[i] == right[j] {
					row[j] = next[j+1] + 1
				} else if next[j] >= row[j+1] {
					// 等价的最短结果始终先删除，不依赖 map 顺序或随机值。
					row[j], direction = next[j], 1
				} else {
					row[j], direction = row[j+1], 2
				}
				directions[cell>>2] |= direction << uint((cell&3)*2)
			}
			next, row = row, next
		}
		i, j := 0, 0
		for i < n && j < m {
			cell := i*m + j
			switch directions[cell>>2] >> uint((cell&3)*2) & 3 {
			case 0:
				steps = append(steps, 0)
				i++
				j++
			case 1:
				steps = append(steps, -1)
				i++
			case 2:
				steps = append(steps, 1)
				j++
			}
		}
		left, right = left[i:], right[j:]
	}
	for range left {
		steps = append(steps, -1)
	}
	for range right {
		steps = append(steps, 1)
	}
	for range suffix {
		steps = append(steps, 0)
	}
	return steps
}

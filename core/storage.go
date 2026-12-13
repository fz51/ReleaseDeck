package core

import (
	"bytes"
	"encoding/json"
	"math"
)

const (
	storageMaxRows          = 256
	storageMaxVolume        = 512
	storageMaxSize    int64 = 2 * 1024 * 1024 * 1024
	storageMaxReserve int64 = 1 << 40
	storageMaxCarry   int64 = 1 << 50
)

// 行内所有字段均使用 int64；32 位 Android 上也不能先转换成 int。
// 这里只计算匿名卷预算，不读取磁盘、路径、账号或远端状态。
func storageRequest(fields map[string]json.RawMessage) []byte {
	if len(fields) != 4 {
		return failure("invalid")
	}
	for key := range fields {
		if key != "v" && key != "op" && key != "reserve" && key != "rows" {
			return failure("invalid")
		}
	}
	reserve, err := strictInt(fields["reserve"])
	if err != nil || reserve < 0 || reserve > storageMaxReserve {
		return failure("invalid")
	}
	raw := bytes.TrimSpace(fields["rows"])
	if len(raw) == 0 || raw[0] != '[' {
		return failure("invalid")
	}
	var values []json.RawMessage
	if json.Unmarshal(raw, &values) != nil || len(values) < 1 || len(values) > storageMaxRows {
		return failure("invalid")
	}
	rows := make([][8]int64, len(values))
	for i, rawRow := range values {
		rawRow = bytes.TrimSpace(rawRow)
		if len(rawRow) == 0 || rawRow[0] != '[' {
			return failure("invalid")
		}
		var cells []json.RawMessage
		if json.Unmarshal(rawRow, &cells) != nil || len(cells) != 8 {
			return failure("invalid")
		}
		for j, cell := range cells {
			value, err := strictInt(cell)
			if err != nil {
				return failure("invalid")
			}
			rows[i][j] = value
		}
	}
	results, ok := storagePlan(reserve, rows)
	if !ok {
		return failure("invalid")
	}
	response, err := json.Marshal(struct {
		V    int        `json:"v"`
		OK   bool       `json:"ok"`
		Rows [][7]int64 `json:"rows"`
	}{1, true, results})
	if err != nil || len(response) > maxRequest {
		return failure("internal")
	}
	return response
}

// 仅用于非负容量相加。先检查再计算，避免整数环绕伪造充足空间。
func storageAdd(a, b int64) (int64, bool) {
	if a < 0 || b < 0 || a > math.MaxInt64-b {
		return 0, false
	}
	return a + b, true
}

func storageRequired(prior, peak, reserve int64) (int64, bool) {
	sum, ok := storageAdd(prior, peak)
	if !ok {
		return 0, false
	}
	return storageAdd(sum, reserve)
}

// 输入行：[目标卷,收件箱卷,目标剩余,收件箱剩余,制品,展开量,目标carry,收件箱carry]。
// 输出行：[目标prior,目标peak,收件箱prior,收件箱peak,保留后,目标margin,收件箱margin]。
func storagePlan(reserve int64, rows [][8]int64) ([][7]int64, bool) {
	if reserve < 0 || reserve > storageMaxReserve || len(rows) < 1 || len(rows) > storageMaxRows {
		return nil, false
	}
	var seen [storageMaxVolume + 1]bool
	var carry [storageMaxVolume + 1]int64
	// 先核对全批语义。后行无效时不能返回前缀，也不能根据前行余额提前结束。
	for _, row := range rows {
		target, inbox := row[0], row[1]
		if target < 1 || target > storageMaxVolume || inbox < 1 || inbox > storageMaxVolume ||
			row[2] < 0 || row[3] < 0 || row[4] < 1 || row[4] > storageMaxSize ||
			row[5] < -1 || row[5] > storageMaxSize ||
			row[6] < 0 || row[6] > storageMaxCarry || row[7] < 0 || row[7] > storageMaxCarry ||
			target == inbox && row[2] != row[3] {
			return nil, false
		}
		for _, pair := range [][2]int64{{target, row[6]}, {inbox, row[7]}} {
			// 仅经过范围检查的卷号可作为下标；不把字节数转换成 int。
			id := int(pair[0])
			if seen[id] && carry[id] != pair[1] {
				return nil, false
			}
			seen[id], carry[id] = true, pair[1]
		}
	}

	var retained [storageMaxVolume + 1]int64
	results := make([][7]int64, len(rows))
	for i, row := range rows {
		target, inbox := int(row[0]), int(row[1])
		size, expanded := row[4], row[5]
		prior, ok := storageAdd(carry[target], retained[target])
		if !ok {
			return nil, false
		}
		peak := size
		if target == inbox {
			peak, ok = storageAdd(size, size)
			if !ok {
				return nil, false
			}
		}
		keep := size
		if expanded >= 0 {
			keep = expanded
			unpack, ok := storageAdd(size, expanded)
			if !ok {
				return nil, false
			}
			if unpack > peak {
				peak = unpack
			}
		}
		after, ok := storageAdd(prior, keep)
		if !ok {
			return nil, false
		}
		required, ok := storageRequired(prior, peak, reserve)
		if !ok {
			return nil, false
		}
		// free 和 required 都非负且不超过 MaxInt64，差值不会溢出。
		result := [7]int64{prior, peak, 0, 0, after, row[2] - required, 0}
		if target != inbox {
			inboxPrior, ok := storageAdd(carry[inbox], retained[inbox])
			if !ok {
				return nil, false
			}
			inboxRequired, ok := storageRequired(inboxPrior, size, reserve)
			if !ok {
				return nil, false
			}
			result[2], result[3], result[6] = inboxPrior, size, row[3]-inboxRequired
		}
		// 即使本行不足，仍保守累计本行新版本，继续给出后续全部预算。
		retained[target], ok = storageAdd(retained[target], keep)
		if !ok {
			return nil, false
		}
		results[i] = result
	}
	return results, true
}

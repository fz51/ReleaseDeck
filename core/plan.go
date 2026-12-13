package core

import "encoding/json"

const (
	planMaxItems         = 64 // one bit per manifest entry
	planItemLimit  int64 = 2 << 30
	planTotalLimit int64 = 8 << 30
)

type planResult struct {
	Version      int     `json:"v"`
	OK           bool    `json:"ok"`
	Order        []int   `json:"order"`
	Dependencies [][]int `json:"dependencies"`
	Total        int64   `json:"total"`
}

func plan(request []byte) []byte {
	fields, err := decodeObject(request)
	if err != nil || len(fields) != 4 {
		return failure("invalid")
	}
	version, err := strictInt(fields["v"])
	var op string
	if err != nil || version != 1 || json.Unmarshal(fields["op"], &op) != nil || op != "plan" {
		return failure("invalid")
	}

	// Preserve JSON number tokens. In particular a null dependency must never
	// silently turn into the valid service index zero.
	var rows, sizes []json.RawMessage
	if json.Unmarshal(fields["deps"], &rows) != nil || len(rows) < 1 || len(rows) > planMaxItems ||
		json.Unmarshal(fields["sizes"], &sizes) != nil || len(rows) != len(sizes) {
		return failure("invalid")
	}

	var total int64
	direct := make([]uint64, len(rows))
	for i, row := range rows {
		size, err := strictInt(sizes[i])
		if err != nil || size < 1 || size > planItemLimit {
			return failure("invalid")
		}
		total += size
		if total > planTotalLimit {
			return failure("invalid")
		}

		var refs []json.RawMessage
		if json.Unmarshal(row, &refs) != nil || refs == nil || len(refs) >= len(rows) {
			return failure("invalid")
		}
		for _, ref := range refs {
			parent, err := strictInt(ref)
			if err != nil || parent < 0 || parent >= int64(len(rows)) || parent == int64(i) {
				return failure("invalid")
			}
			bit := uint64(1) << parent
			if direct[i]&bit != 0 {
				return failure("invalid")
			}
			direct[i] |= bit
		}
	}

	result := planResult{
		Version: 1, OK: true,
		Order:        make([]int, 0, len(rows)),
		Dependencies: make([][]int, len(rows)),
		Total:        total,
	}
	var done uint64
	ancestors := make([]uint64, len(rows))
	for len(result.Order) < len(rows) {
		// Match ReleaseManifest.ordered: reconsider the entire manifest after
		// each choice. A newly ready item can outrank an older ready item.
		next := -1
		for i, parents := range direct {
			if done&(1<<i) == 0 && parents&^done == 0 {
				next = i
				break
			}
		}
		if next < 0 {
			return failure("invalid")
		}

		// All parents already have complete ancestor sets. List their union in
		// execution order but store it at the original service index.
		ancestors[next] = direct[next]
		for _, parent := range result.Order {
			if direct[next]&(1<<parent) != 0 {
				ancestors[next] |= ancestors[parent]
			}
		}
		ordered := []int{}
		for _, upstream := range result.Order {
			if ancestors[next]&(1<<upstream) != 0 {
				ordered = append(ordered, upstream)
			}
		}
		result.Dependencies[next] = ordered
		result.Order = append(result.Order, next)
		done |= 1 << next
	}
	response, err := json.Marshal(result)
	if err != nil {
		return failure("invalid")
	}
	return response
}

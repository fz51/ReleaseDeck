package core

import (
	"encoding/hex"
	"encoding/json"
	"strings"
	"sync"
)

const maxBatchItems = 64
const maxBatchSize int64 = 8 * 1024 * 1024 * 1024

type batchHasher func(string, int64) (string, string)

func parseBatchFields(fields map[string]json.RawMessage) ([]string, []int64, string) {
	if len(fields) != 4 {
		return nil, nil, "invalid"
	}
	for key := range fields {
		if key != "v" && key != "op" && key != "paths" && key != "sizes" {
			return nil, nil, "invalid"
		}
	}
	var rawPaths, rawSizes []json.RawMessage
	if json.Unmarshal(fields["paths"], &rawPaths) != nil ||
		json.Unmarshal(fields["sizes"], &rawSizes) != nil ||
		len(rawPaths) < 1 || len(rawPaths) > maxBatchItems || len(rawSizes) != len(rawPaths) {
		return nil, nil, "invalid"
	}
	paths := make([]string, len(rawPaths))
	sizes := make([]int64, len(rawPaths))
	var total int64
	// Finish every syntactic and resource check before opening a single file.
	for i := range rawPaths {
		if json.Unmarshal(rawPaths[i], &paths[i]) != nil || !validHashPath(paths[i]) {
			return nil, nil, "invalid"
		}
		size, err := strictInt(rawSizes[i])
		if err != nil || size < 1 || size > maxHashSize || size > maxBatchSize-total {
			return nil, nil, "invalid"
		}
		sizes[i] = size
		total += size
	}
	return paths, sizes, ""
}

func batchRequest(fields map[string]json.RawMessage, deployment bool) []byte {
	var flags json.RawMessage
	if deployment {
		flags = fields["archives"]
		delete(fields, "archives") // decoder map belongs only to this request
	}
	paths, sizes, code := parseBatchFields(fields)
	if code != "" {
		return failure(code)
	}
	var inspections []*archiveInspection
	hash := hashFile
	if deployment {
		index, results, ok := parseDeployment(paths, sizes, flags)
		if !ok {
			return failure("invalid")
		}
		hash = index.hash
		inspections = results
	}
	sums, code := hashBatch(paths, sizes, hash)
	if code != "" {
		return failure(code)
	}
	// Defensive protocol validation never exposes an unexpected worker result.
	for _, sum := range sums {
		if len(sum) != 64 || strings.ToLower(sum) != sum {
			return failure("unavailable")
		}
		if _, err := hex.DecodeString(sum); err != nil {
			return failure("unavailable")
		}
	}
	response, err := json.Marshal(struct {
		V           int                  `json:"v"`
		OK          bool                 `json:"ok"`
		SHA256      []string             `json:"sha256"`
		Sizes       []int64              `json:"sizes"`
		Inspections []*archiveInspection `json:"inspections,omitempty"`
	}{1, true, sums, sizes, inspections})
	if err != nil || len(response) >= maxRequest {
		return failure("unavailable")
	}
	return response
}

type batchKey struct {
	path string
	size int64
}
type batchJob struct {
	key       batchKey
	sum, code string
}

// A worker panic must not terminate the process or bypass joining the other
// worker. checkedHashFile's defers still close every handle while unwinding.
func batchOne(hash batchHasher, key batchKey) (sum, code string) {
	defer func() {
		if recover() != nil {
			sum, code = "", "unavailable"
		}
	}()
	sum, code = hash(key.path, key.size)
	switch code {
	case "", "invalid", "changed", "unavailable":
	default:
		sum, code = "", "unavailable"
	}
	if code != "" {
		sum = ""
	}
	return sum, code
}

// The queue and every result belong to this call. There are at most two workers,
// and Wait always completes before any response is returned. On a failure no
// further jobs are dispatched; already-running read-only checks are joined.
func hashBatch(paths []string, sizes []int64, hash batchHasher) ([]string, string) {
	if len(paths) < 1 || len(paths) > maxBatchItems || len(paths) != len(sizes) {
		return nil, "invalid"
	}
	jobs := make([]batchJob, 0, len(paths))
	positions := make([]int, len(paths))
	known := make(map[batchKey]int, len(paths))
	for i, path := range paths {
		key := batchKey{path, sizes[i]}
		if index, exists := known[key]; exists {
			positions[i] = index
			continue
		}
		positions[i] = len(jobs)
		known[key] = len(jobs)
		jobs = append(jobs, batchJob{key: key})
	}
	var mutex sync.Mutex
	next := 0
	stopped := false
	var workers sync.WaitGroup
	count := min(2, len(jobs))
	workers.Add(count)
	for range count {
		go func() {
			defer workers.Done()
			for {
				mutex.Lock()
				if stopped || next == len(jobs) {
					mutex.Unlock()
					return
				}
				index := next
				next++
				mutex.Unlock()
				sum, code := batchOne(hash, jobs[index].key)
				jobs[index].sum, jobs[index].code = sum, code
				if code != "" {
					mutex.Lock()
					stopped = true
					mutex.Unlock()
					return
				}
			}
		}()
	}
	workers.Wait()
	// Jobs are ordered by their first occurrence in the input. If concurrent
	// checks fail, return the earliest such failure, never a partial digest set.
	for _, job := range jobs {
		if job.code != "" {
			return nil, job.code
		}
	}
	result := make([]string, len(paths))
	for i, index := range positions {
		result[i] = jobs[index].sum
	}
	return result, ""
}

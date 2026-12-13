package core

import (
	"bytes"
	"encoding/json"
	"math/rand"
	"reflect"
	"strings"
	"sync"
	"testing"
)

func linesInput(left, right []int) []byte {
	// 调用方必须显式用空 slice 表示空侧；nil 留给拒绝测试。
	data, err := json.Marshal(struct {
		V     int    `json:"v"`
		Op    string `json:"op"`
		Left  []int  `json:"left"`
		Right []int  `json:"right"`
	}{1, "lines", left, right})
	if err != nil {
		panic(err)
	}
	return data
}

func linesReply(t *testing.T, request []byte) []int8 {
	t.Helper()
	before := bytes.Clone(request)
	response := Handle(request)
	if !bytes.Equal(request, before) {
		t.Fatal("mutated request")
	}
	fields, err := decodeObject(response)
	if err != nil || len(fields) != 3 || string(fields["v"]) != "1" || string(fields["ok"]) != "true" {
		t.Fatalf("invalid response: %s", response)
	}
	var raw []json.RawMessage
	if len(fields["steps"]) == 0 || fields["steps"][0] != '[' || json.Unmarshal(fields["steps"], &raw) != nil {
		t.Fatalf("steps must be an array: %s", response)
	}
	steps := make([]int8, len(raw))
	for i, value := range raw {
		step, err := strictInt(value)
		if err != nil || step < -1 || step > 1 {
			t.Fatalf("invalid step at %d: %s", i, response)
		}
		steps[i] = int8(step)
	}
	return steps
}

func linesReplay(t *testing.T, left, right []int, steps []int8) int {
	t.Helper()
	i, j, edits := 0, 0, 0
	for index, step := range steps {
		switch step {
		case -1:
			if i == len(left) {
				t.Fatalf("delete past left at step %d", index)
			}
			i++
			edits++
		case 0:
			if i == len(left) || j == len(right) || left[i] != right[j] {
				t.Fatalf("invalid match at step %d", index)
			}
			i++
			j++
		case 1:
			if j == len(right) {
				t.Fatalf("insert past right at step %d", index)
			}
			j++
			edits++
		default:
			t.Fatalf("invalid step %d", step)
		}
	}
	if i != len(left) || j != len(right) {
		t.Fatalf("incomplete consumption: %d/%d %d/%d", i, len(left), j, len(right))
	}
	return edits
}

// 独立的正向编辑距离矩阵，不使用生产 LCS 或方向图，且没有替换操作。
func linesEditOracle(left, right []int) int {
	distance := make([][]int, len(left)+1)
	for i := range distance {
		distance[i] = make([]int, len(right)+1)
		distance[i][0] = i
	}
	for j := range distance[0] {
		distance[0][j] = j
	}
	for i := 1; i <= len(left); i++ {
		for j := 1; j <= len(right); j++ {
			best := min(distance[i-1][j]+1, distance[i][j-1]+1)
			if left[i-1] == right[j-1] {
				best = min(best, distance[i-1][j-1])
			}
			distance[i][j] = best
		}
	}
	return distance[len(left)][len(right)]
}

func TestLinesExactStepsAndTies(t *testing.T) {
	for _, tc := range []struct {
		name        string
		left, right []int
		want        []int8
	}{
		{"both empty", []int{}, []int{}, []int8{}},
		{"left empty", []int{}, []int{1, 8192}, []int8{1, 1}},
		{"right empty", []int{1, 8192}, []int{}, []int8{-1, -1}},
		{"equal", []int{1, 2, 1}, []int{1, 2, 1}, []int8{0, 0, 0}},
		{"required example", []int{1, 2}, []int{2, 3}, []int8{-1, 0, 1}},
		{"delete before insert", []int{1}, []int{2}, []int8{-1, 1}},
		{"equal LCS deletion tie", []int{1, 2}, []int{2, 1}, []int8{-1, 0, 1}},
		{"common prefix first", []int{1, 1}, []int{1}, []int8{0, -1}},
		{"common suffix first", []int{1, 2}, []int{2, 2}, []int8{-1, 1, 0}},
		{"prefix and suffix", []int{1, 2, 3}, []int{1, 4, 3}, []int8{0, -1, 1, 0}},
		{"shifted overlap", []int{1, 2, 3}, []int{2, 3, 4}, []int8{-1, 0, 0, 1}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			request := linesInput(tc.left, tc.right)
			steps := linesReply(t, request)
			if !reflect.DeepEqual(steps, tc.want) {
				t.Fatalf("got %v, want %v", steps, tc.want)
			}
			if got := linesReplay(t, tc.left, tc.right, steps); got != linesEditOracle(tc.left, tc.right) {
				t.Fatalf("not shortest: %d", got)
			}
		})
	}
	const whitespace = " { \"v\" : 1, \"op\" : \"lines\", \"left\" : [ 1 , 2 ], \"right\" : [ 2 , 3 ] } "
	if got := linesReply(t, []byte(whitespace)); !reflect.DeepEqual(got, []int8{-1, 0, 1}) {
		t.Fatalf("whitespace changed result: %v", got)
	}
	if got := string(Handle(linesInput([]int{}, []int{}))); got != `{"v":1,"ok":true,"steps":[]}` {
		t.Fatalf("empty response is not canonical: %s", got)
	}
}

func TestLinesRejectInvalidRequests(t *testing.T) {
	for _, request := range []string{
		`{"v":1,"op":"lines","left":[]}`,
		`{"v":1,"op":"lines","right":[]}`,
		`{"v":1,"op":"lines","Left":[],"right":[]}`,
		`{"v":1,"op":"lines","left":[],"right":[],"extra":0}`,
		`{"v":1,"op":"lines","left":[],"right":[],"left":[]}`,
		`{"v":1,"op":"lines","left":[],"right":[],"\\u0076":1}`,
		`{"v":null,"op":"lines","left":[],"right":[]}`,
		`{"v":1.0,"op":"lines","left":[],"right":[]}`,
		`{"v":"1","op":"lines","left":[],"right":[]}`,
		`{"v":1,"op":null,"left":[],"right":[]}`,
		`{"v":1,"op":"lines","left":[],"right":[]} {}`,
		`{"v":1,"op":"lines","left":[1,],"right":[]}`,
	} {
		if got := Handle([]byte(request)); !bytes.Equal(got, failure("invalid")) {
			t.Fatalf("accepted invalid request: %s -> %s", request, got)
		}
	}
	for _, value := range []string{`null`, `true`, `false`, `0`, `{}`, `""`, `"[]"`, `[null]`, `[true]`, `[false]`, `[{}]`, `[[]]`, `["1"]`, `[0]`, `[-0]`, `[-1]`, `[1.0]`, `[1e0]`, `[1E0]`, `[8193]`, `[9223372036854775808]`, `[1e300]`} {
		for _, request := range []string{
			`{"v":1,"op":"lines","left":` + value + `,"right":[]}`,
			`{"v":1,"op":"lines","left":[],"right":` + value + `}`,
		} {
			if got := Handle([]byte(request)); !bytes.Equal(got, failure("invalid")) {
				t.Fatalf("accepted invalid side: %s -> %s", request, got)
			}
		}
	}
	long := make([]int, maxLineCount+1)
	for i := range long {
		long[i] = 1
	}
	for _, request := range [][]byte{linesInput(long, []int{}), linesInput([]int{}, long)} {
		if got := Handle(request); !bytes.Equal(got, failure("invalid")) {
			t.Fatal("accepted too many lines")
		}
	}
	empty := linesInput([]int{}, []int{})
	atLimit := append(bytes.Clone(empty), bytes.Repeat([]byte(" "), maxRequest-len(empty))...)
	linesReply(t, atLimit)
	if got := Handle(append(atLimit, ' ')); !bytes.Equal(got, failure("invalid")) {
		t.Fatal("accepted oversized JSON")
	}
	if got := Handle(append(bytes.Clone(empty), 0xff)); !bytes.Equal(got, failure("invalid")) {
		t.Fatal("accepted malformed UTF-8")
	}
}

func TestLinesRandomIndependentShortestPaths(t *testing.T) {
	rng := rand.New(rand.NewSource(23711))
	for trial := 0; trial < 1000; trial++ {
		left := make([]int, rng.Intn(37))
		right := make([]int, rng.Intn(37))
		for i := range left {
			left[i] = 1 + rng.Intn(7)
		}
		for i := range right {
			right[i] = 1 + rng.Intn(7)
		}
		request := linesInput(left, right)
		reply := Handle(request)
		steps := linesReply(t, request)
		edits := linesReplay(t, left, right, steps)
		if want := linesEditOracle(left, right); edits != want {
			t.Fatalf("trial %d: %d edits, want %d; left=%v right=%v", trial, edits, want, left, right)
		}
		if !bytes.Equal(reply, Handle(request)) {
			t.Fatalf("trial %d: nondeterministic result", trial)
		}
	}
}

func TestLinesMaximumInputs(t *testing.T) {
	left, right := make([]int, maxLineCount), make([]int, maxLineCount)
	for i := range left {
		left[i], right[i] = i+1, maxLineCount+i+1
	}
	steps := linesReply(t, linesInput(left, right))
	if len(steps) != 2*maxLineCount || linesReplay(t, left, right, steps) != 2*maxLineCount {
		t.Fatal("bad maximum disjoint result")
	}
	for i, step := range steps {
		if i < maxLineCount && step != -1 || i >= maxLineCount && step != 1 {
			t.Fatalf("deletion tie order changed at %d", i)
		}
	}
	for i := range left {
		left[i], right[i] = 1+i%2, 2-i%2
	}
	steps = linesReply(t, linesInput(left, right))
	if linesReplay(t, left, right, steps) != 2 || steps[0] != -1 || steps[len(steps)-1] != 1 {
		t.Fatal("bad maximum overlapping result")
	}
	for i := range left {
		left[i], right[i] = maxLineID, maxLineID
	}
	steps = linesReply(t, linesInput(left, right))
	if len(steps) != maxLineCount || linesReplay(t, left, right, steps) != 0 {
		t.Fatal("bad maximum common-prefix result")
	}
}

func TestLinesConcurrentIsolation(t *testing.T) {
	// 所有请求和结果独立；并发测试也可由 go test -race 复验。
	var workers sync.WaitGroup
	errors := make(chan string, 32)
	for i := 0; i < 32; i++ {
		workers.Add(1)
		go func(id int) {
			defer workers.Done()
			request := linesInput([]int{id + 1, id + 2}, []int{id + 2, id + 3})
			for j := 0; j < 20; j++ {
				if string(Handle(request)) != `{"v":1,"ok":true,"steps":[-1,0,1]}` {
					errors <- "shared or invalid result"
					return
				}
			}
		}(i)
	}
	workers.Wait()
	close(errors)
	for message := range errors {
		t.Error(message)
	}
}

func BenchmarkLinesWorstCase(b *testing.B) {
	left, right := make([]uint16, maxLineCount), make([]uint16, maxLineCount)
	for i := range left {
		left[i], right[i] = uint16(i+1), uint16(maxLineCount+i+1)
	}
	b.ReportAllocs()
	for i := 0; i < b.N; i++ {
		if steps := lineSteps(left, right); len(steps) != 2*maxLineCount {
			b.Fatal("incomplete result")
		}
	}
}

// 防止拒绝用例在编辑时意外把转义键写成普通额外字段。
func TestLinesRejectEscapedDuplicateKey(t *testing.T) {
	request := `{"v":1,"op":"lines","left":[],"right":[],"\u006ceft":[]}`
	if !strings.Contains(request, `\u006c`) || !bytes.Equal(Handle([]byte(request)), failure("invalid")) {
		t.Fatal("accepted escaped duplicate key")
	}
}

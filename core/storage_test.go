package core

import (
	"bytes"
	"encoding/json"
	"math"
	"math/big"
	"math/rand"
	"reflect"
	"strconv"
	"strings"
	"sync"
	"testing"
)

func storageInput(reserve int64, rows [][8]int64) []byte {
	data, err := json.Marshal(struct {
		V       int        `json:"v"`
		Op      string     `json:"op"`
		Reserve int64      `json:"reserve"`
		Rows    [][8]int64 `json:"rows"`
	}{1, "storage", reserve, rows})
	if err != nil {
		panic(err)
	}
	return data
}

func storageReply(t *testing.T, request []byte) [][7]int64 {
	t.Helper()
	before := bytes.Clone(request)
	response := Handle(request)
	if !bytes.Equal(request, before) {
		t.Fatal("mutated request")
	}
	fields, err := decodeObject(response)
	if err != nil || len(fields) != 3 || string(fields["v"]) != "1" || string(fields["ok"]) != "true" {
		t.Fatalf("invalid storage response: %s", response)
	}
	var raw []json.RawMessage
	if len(fields["rows"]) == 0 || fields["rows"][0] != '[' ||
		json.Unmarshal(fields["rows"], &raw) != nil || len(raw) == 0 {
		t.Fatalf("rows are not a nonempty array: %s", response)
	}
	result := make([][7]int64, len(raw))
	for i, row := range raw {
		var cells []json.RawMessage
		if json.Unmarshal(row, &cells) != nil || len(cells) != 7 {
			t.Fatalf("invalid row width: %s", response)
		}
		for j, cell := range cells {
			value, err := strictInt(cell)
			if err != nil {
				t.Fatalf("noncanonical result integer: %s", cell)
			}
			result[i][j] = value
		}
	}
	return result
}

func TestStorageSequentialVolumesAndQuota(t *testing.T) {
	input := [][8]int64{
		{1, 1, 1000, 1000, 100, 300, 20, 20},
		{1, 2, 900, 1000, 50, -1, 20, 7},
		{2, 1, 500, 800, 60, 0, 7, 20},
		{2, 2, 300, 300, 70, -1, 7, 7},
		{1, 1, 10, 10, 1, -1, 20, 20},
	}
	want := [][7]int64{
		{20, 400, 0, 0, 320, 570, 0},
		{320, 50, 7, 50, 370, 520, 933},
		{7, 60, 370, 60, 7, 423, 360},
		{7, 140, 0, 0, 77, 143, 0},
		{370, 2, 0, 0, 371, -372, 0},
	}
	request := storageInput(10, input)
	if got := storageReply(t, request); !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
	first := Handle(request)
	for i := 0; i < 5; i++ {
		if !bytes.Equal(first, Handle(request)) {
			t.Fatal("nondeterministic response")
		}
	}
	// 第一行空间不足，也必须给出第二行递增后的保留量和缺口。
	got := storageReply(t, storageInput(0, [][8]int64{
		{1, 2, 0, 0, 10, -1, 0, 0},
		{1, 2, 0, 0, 20, -1, 0, 0},
	}))
	if !reflect.DeepEqual(got, [][7]int64{{0, 10, 0, 10, 10, -10, -10}, {10, 20, 0, 20, 30, -30, -20}}) {
		t.Fatalf("stopped on insufficient capacity: %v", got)
	}
}

func TestStorageSameVolumePeaksAndEmptyZip(t *testing.T) {
	for _, tc := range []struct {
		name                     string
		expanded, peak, retained int64
	}{
		{"ordinary file", -1, 200, 100},
		{"empty zip", 0, 200, 0},
		{"small zip", 20, 200, 20},
		{"equal zip", 100, 200, 100},
		{"large zip", 300, 400, 300},
	} {
		t.Run(tc.name, func(t *testing.T) {
			result := storageReply(t, storageInput(7, [][8]int64{{512, 512, tc.peak + 7, tc.peak + 7, 100, tc.expanded, 0, 0}}))
			want := [7]int64{0, tc.peak, 0, 0, tc.retained, 0, 0}
			if len(result) != 1 || result[0] != want {
				t.Fatalf("got %v, want %v", result, want)
			}
		})
	}
}

func TestStorageInt64BoundariesAndMaximumRows(t *testing.T) {
	const size int64 = 2147483648
	const reserve int64 = 1099511627776
	const carry int64 = 1125899906842624
	got := storageReply(t, storageInput(reserve, [][8]int64{
		{512, 512, 0, 0, size, size, carry, carry},
		{512, 511, math.MaxInt64, math.MaxInt64, size, -1, carry, carry},
	}))
	want := [][7]int64{
		{carry, 2 * size, 0, 0, carry + size, -(carry + 2*size + reserve), 0},
		{carry + size, size, carry, size, carry + 2*size,
			math.MaxInt64 - (carry + 2*size + reserve), math.MaxInt64 - (carry + size + reserve)},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("int64 arithmetic changed: %v", got)
	}
	rows := make([][8]int64, storageMaxRows)
	for i := range rows {
		rows[i] = [8]int64{1, 2, math.MaxInt64, math.MaxInt64, size, size, carry, carry}
	}
	request := storageInput(reserve, rows)
	if len(request) > maxRequest {
		t.Fatal("maximum envelope does not fit the protocol")
	}
	results := storageReply(t, request)
	if len(results) != storageMaxRows {
		t.Fatal("maximum row count changed")
	}
	for i, result := range results {
		prior := carry + int64(i)*size
		if result != [7]int64{prior, 2 * size, carry, size, prior + size,
			math.MaxInt64 - (prior + 2*size + reserve), math.MaxInt64 - (carry + size + reserve)} {
			t.Fatalf("incorrect retained amount at %d: %v", i, result)
		}
	}
	// 每行使用不同的两个卷号，正好覆盖 1..512，不能受 int32 窄化影响。
	for i := range rows {
		rows[i] = [8]int64{int64(i + 1), int64(storageMaxRows + i + 1), 10, 10, 1, -1, 0, 0}
	}
	for _, result := range storageReply(t, storageInput(0, rows)) {
		if result != [7]int64{0, 1, 0, 1, 1, 9, 9} {
			t.Fatalf("volume bookkeeping leaked: %v", result)
		}
	}
}

func TestStorageRejectMalformedRequestsAtomically(t *testing.T) {
	const row = `[1,2,1000,1000,7,-1,0,0]`
	for _, request := range []string{
		`{"v":1,"op":"storage","reserve":0}`,
		`{"v":1,"op":"storage","rows":[` + row + `]}`,
		`{"v":1,"op":"storage","reserve":0,"rows":[` + row + `],"extra":0}`,
		`{"v":1,"op":"storage","reserve":0,"Rows":[` + row + `]}`,
		`{"v":1,"op":"storage","reserve":0,"reserve":0,"rows":[` + row + `]}`,
		`{"v":1,"op":"storage","reserve":0,"rows":[` + row + `],"\u0072ows":[]}`,
		`{"v":1.0,"op":"storage","reserve":0,"rows":[` + row + `]}`,
		`{"v":null,"op":"storage","reserve":0,"rows":[` + row + `]}`,
		`{"v":1,"op":null,"reserve":0,"rows":[` + row + `]}`,
		`{"v":1,"op":"storage","reserve":0,"rows":[` + row + `]} {}`,
	} {
		if got := Handle([]byte(request)); !bytes.Equal(got, failure("invalid")) {
			t.Fatalf("accepted malformed request: %s -> %s", request, got)
		}
	}
	for _, reserve := range []string{`null`, `true`, `false`, `""`, `"0"`, `[]`, `{}`, `-0`, `-1`, `0.0`, `1e0`, `1099511627777`, `9223372036854775808`} {
		request := `{"v":1,"op":"storage","reserve":` + reserve + `,"rows":[` + row + `]}`
		if got := Handle([]byte(request)); !bytes.Equal(got, failure("invalid")) {
			t.Fatalf("accepted reserve: %s", request)
		}
	}
	for _, rows := range []string{`null`, `true`, `false`, `0`, `""`, `"[]"`, `{}`, `[]`, `[null]`, `[true]`, `[{}]`, `[[]]`, `[[1,2,1000,1000,7,-1,0]]`, `[[1,2,1000,1000,7,-1,0,0,0]]`, `[` + row + `,null]`} {
		request := `{"v":1,"op":"storage","reserve":0,"rows":` + rows + `}`
		if got := Handle([]byte(request)); !bytes.Equal(got, failure("invalid")) {
			t.Fatalf("accepted invalid rows: %s", request)
		}
	}
	// 每一列分别拒绝 null、布尔、字符串、小数、指数、越界整数和负零。
	for column := 0; column < 8; column++ {
		for _, value := range []string{`null`, `true`, `false`, `""`, `"1"`, `{}`, `[]`, `1.0`, `1e0`, `-0`, `9223372036854775808`} {
			cells := []string{"1", "2", "1000", "1000", "7", "-1", "0", "0"}
			cells[column] = value
			request := `{"v":1,"op":"storage","reserve":0,"rows":[` + row + `,[` + strings.Join(cells, ",") + `]]}`
			if got := Handle([]byte(request)); !bytes.Equal(got, failure("invalid")) {
				t.Fatalf("accepted invalid final row column %d: %s", column, request)
			}
		}
	}
	tooMany := make([][8]int64, storageMaxRows+1)
	for i := range tooMany {
		tooMany[i] = [8]int64{1, 2, 1000, 1000, 1, -1, 0, 0}
	}
	if got := Handle(storageInput(0, tooMany)); !bytes.Equal(got, failure("invalid")) {
		t.Fatal("accepted more than 256 rows")
	}
	valid := storageInput(0, [][8]int64{{1, 2, 1000, 1000, 7, -1, 0, 0}})
	padded := append(bytes.Clone(valid), bytes.Repeat([]byte(" "), maxRequest-len(valid))...)
	storageReply(t, padded)
	if got := Handle(append(padded, ' ')); !bytes.Equal(got, failure("invalid")) {
		t.Fatal("accepted oversized request")
	}
	if got := Handle(append(bytes.Clone(valid), 0xff)); !bytes.Equal(got, failure("invalid")) {
		t.Fatal("accepted invalid UTF-8")
	}
	whitespace := ` { "v" : 1, "op" : "storage", "reserve" : 0, "rows" : [ [ 1, 2, 1000, 1000, 7, -1, 0, 0 ] ] } `
	if got := storageReply(t, []byte(whitespace)); !reflect.DeepEqual(got, [][7]int64{{0, 7, 0, 7, 7, 993, 993}}) {
		t.Fatalf("whitespace changed arithmetic: %v", got)
	}
}

func TestStorageRejectBoundsAndCarryConflicts(t *testing.T) {
	base := [8]int64{1, 2, 1000, 1000, 7, -1, 0, 0}
	for column, bad := range map[int][]int64{
		0: {-1, 0, 513},
		1: {-1, 0, 513},
		2: {-1},
		3: {-1},
		4: {-1, 0, storageMaxSize + 1},
		5: {-2, storageMaxSize + 1},
		6: {-1, storageMaxCarry + 1},
		7: {-1, storageMaxCarry + 1},
	} {
		for _, value := range bad {
			row := base
			row[column] = value
			if got := Handle(storageInput(0, [][8]int64{base, row})); !bytes.Equal(got, failure("invalid")) {
				t.Fatalf("accepted column %d value %d", column, value)
			}
		}
	}
	for _, rows := range [][][8]int64{
		{{1, 1, 1000, 999, 7, -1, 0, 0}},
		{{1, 1, 1000, 1000, 7, -1, 0, 1}},
		{base, {1, 2, 1000, 1000, 7, -1, 1, 0}},
		{base, {3, 1, 1000, 1000, 7, -1, 0, 1}},
		{base, {2, 3, 1000, 1000, 7, -1, 1, 0}},
	} {
		if got := Handle(storageInput(0, rows)); !bytes.Equal(got, failure("invalid")) {
			t.Fatalf("accepted conflicting carry or same-volume free: %v", rows)
		}
	}
	// 显式检查溢出助手。协议边界本身更紧，不依赖其恰好不会触及 MaxInt64。
	for _, pair := range [][2]int64{{math.MaxInt64, 1}, {1, math.MaxInt64}, {-1, 0}, {0, -1}} {
		if _, ok := storageAdd(pair[0], pair[1]); ok {
			t.Fatal("accepted overflowing or negative addition")
		}
	}
	if sum, ok := storageAdd(math.MaxInt64, 0); !ok || sum != math.MaxInt64 {
		t.Fatal("rejected exact int64 boundary")
	}
	if _, ok := storageRequired(math.MaxInt64-1, 1, 1); ok {
		t.Fatal("accepted required-byte overflow")
	}
}

// 用任意精度整数独立模拟每个卷的暂存、解压和持久保留，不调用生产算式。
// 跨行 free 是当前账号的配额快照，不能把它覆盖成此前别行的数值。
func storageBigOracle(reserve int64, rows [][8]int64) [][7]int64 {
	volumes := make(map[int64]*big.Int)
	balance := func(id, carry int64) *big.Int {
		if current := volumes[id]; current != nil {
			return new(big.Int).Set(current)
		}
		return big.NewInt(carry)
	}
	margin := func(free int64, before, peak *big.Int) *big.Int {
		value := big.NewInt(free)
		value.Sub(value, before)
		value.Sub(value, peak)
		return value.Sub(value, big.NewInt(reserve))
	}
	result := make([][7]int64, len(rows))
	for i, row := range rows {
		target, inbox := balance(row[0], row[6]), balance(row[1], row[7])
		peak := big.NewInt(row[4])
		if row[0] == row[1] {
			peak.Add(peak, big.NewInt(row[4]))
		}
		keep := row[4]
		if row[5] >= 0 {
			keep = row[5]
			unpack := new(big.Int).Add(big.NewInt(row[4]), big.NewInt(row[5]))
			if unpack.Cmp(peak) > 0 {
				peak = unpack
			}
		}
		after := new(big.Int).Add(target, big.NewInt(keep))
		values := []*big.Int{target, peak, new(big.Int), new(big.Int), after, margin(row[2], target, peak), new(big.Int)}
		if row[0] != row[1] {
			values[2], values[3], values[6] = inbox, big.NewInt(row[4]), margin(row[3], inbox, big.NewInt(row[4]))
		}
		for j, value := range values {
			if !value.IsInt64() {
				panic("oracle exceeded int64")
			}
			result[i][j] = value.Int64()
		}
		volumes[row[0]] = new(big.Int).Set(after)
	}
	return result
}

func TestStorageRandomIndependentBudgets(t *testing.T) {
	rng := rand.New(rand.NewSource(730978))
	for trial := 0; trial < 200; trial++ {
		var carry [9]int64
		for i := 1; i < len(carry); i++ {
			carry[i] = rng.Int63n(storageMaxCarry + 1)
		}
		reserve := rng.Int63n(storageMaxReserve + 1)
		rows := make([][8]int64, 1+rng.Intn(storageMaxRows))
		for i := range rows {
			target, inbox := 1+rng.Intn(8), 1+rng.Intn(8)
			targetFree, inboxFree := rng.Int63(), rng.Int63()
			if target == inbox {
				inboxFree = targetFree
			}
			expanded := int64(-1)
			if rng.Intn(3) != 0 {
				expanded = rng.Int63n(storageMaxSize + 1)
			}
			rows[i] = [8]int64{int64(target), int64(inbox), targetFree, inboxFree, 1 + rng.Int63n(storageMaxSize), expanded, carry[target], carry[inbox]}
		}
		request := storageInput(reserve, rows)
		got := storageReply(t, request)
		want := storageBigOracle(reserve, rows)
		if !reflect.DeepEqual(got, want) {
			t.Fatalf("trial %d: got %v, want %v", trial, got, want)
		}
		if trial%17 == 0 && !bytes.Equal(Handle(request), Handle(request)) {
			t.Fatalf("trial %d: nondeterministic result", trial)
		}
	}
}

func TestStorageConcurrentIsolation(t *testing.T) {
	var workers sync.WaitGroup
	errors := make(chan string, 32)
	for i := 0; i < 32; i++ {
		workers.Add(1)
		go func(index int) {
			defer workers.Done()
			request := storageInput(int64(index), [][8]int64{{1, 1, 1000, 1000, 100, -1, int64(index), int64(index)}})
			want := `{"v":1,"ok":true,"rows":[[` + strconv.Itoa(index) + `,200,0,0,` + strconv.Itoa(index+100) + `,` + strconv.Itoa(800-2*index) + `,0]]}`
			for j := 0; j < 20; j++ {
				if string(Handle(request)) != want {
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

func BenchmarkStorageMaximumRows(b *testing.B) {
	rows := make([][8]int64, storageMaxRows)
	for i := range rows {
		rows[i] = [8]int64{1, 2, math.MaxInt64, math.MaxInt64, storageMaxSize, storageMaxSize, storageMaxCarry, storageMaxCarry}
	}
	request := storageInput(storageMaxReserve, rows)
	b.ReportAllocs()
	for i := 0; i < b.N; i++ {
		if result := Handle(request); bytes.Equal(result, failure("invalid")) || bytes.Equal(result, failure("internal")) {
			b.Fatal("invalid maximum result")
		}
	}
}

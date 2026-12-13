package core

import (
	"encoding/json"
	"math/rand"
	"slices"
	"strings"
	"testing"
)

func planInput(t *testing.T, deps [][]int, sizes []int64) []byte {
	t.Helper()
	in, err := json.Marshal(map[string]any{"v": 1, "op": "plan", "deps": deps, "sizes": sizes})
	if err != nil {
		t.Fatal(err)
	}
	return in
}

func checkPlan(t *testing.T, in []byte, want string) {
	t.Helper()
	if got := string(plan(in)); got != want {
		t.Fatalf("plan(%q) = %s, want %s", in, got, want)
	}
}

func TestPlanStableClosure(t *testing.T) {
	checkPlan(t, []byte(`{"v":1,"op":"plan","deps":[[1],[]],"sizes":[1,2]}`),
		`{"v":1,"ok":true,"order":[1,0],"dependencies":[[1],[]],"total":3}`)
	// 6 is already ready when 5 completes, but 3, 2, 4, 1, 0 each
	// take priority. Diamond paths and redundant direct edges merge once.
	deps := [][]int{{1, 3}, {4, 2}, {3}, {5}, {5}, {}, {}, {6, 3, 1}, {7, 6, 5, 2}}
	checkPlan(t, planInput(t, deps, []int64{1, 2, 3, 4, 5, 6, 7, 8, 9}),
		`{"v":1,"ok":true,"order":[5,3,2,4,1,0,6,7,8],"dependencies":[[5,3,2,4,1],[5,3,2,4],[5,3],[5],[5],[],[],[5,3,2,4,1,6],[5,3,2,4,1,6,7]],"total":45}`)
}

const invalidPlanJSON = `{"v":1,"ok":false,"error":"invalid"}`

func TestPlanStrictSchema(t *testing.T) {
	const base = `{"v":1,"op":"plan","deps":[[],[0]],"sizes":[1,2]}`
	for _, input := range []string{
		"", "null", "[]", "{}", base + " null", base + base, base[:len(base)-1], "\xff" + base,
		`{"op":"plan","deps":[[],[0]],"sizes":[1,2]}`,
		`{"v":1,"deps":[[],[0]],"sizes":[1,2]}`,
		`{"v":1,"op":"plan","sizes":[1]}`,
		`{"v":1,"op":"plan","deps":[[]]}`,
		`{"v":1,"op":"plan","deps":[[]],"sizes":[1],"x":0}`,
		`{"v":1,"op":"plan","deps":[[]],"sizes":[1],"v":1}`,
		`{"v":1,"op":"plan","deps":[[]],"sizes":[1],"si\u007aes":[2]}`,
		`{"v":1,"op":"plan","deps":[],"sizes":[]}`,
		`{"v":1,"op":"plan","deps":[[]],"sizes":[1,2]}`,
		`{"v":1,"op":"plan","deps":[[1],[0]],"sizes":[1,2]}`,
		`{"v":1,"op":"plan","deps":[[],[2],[3],[1]],"sizes":[1,1,1,1]}`,
		`{"v":1,"op":"plan","deps":[[1,1],[],[]],"sizes":[1,1,1]}`,
	} {
		checkPlan(t, []byte(input), invalidPlanJSON)
	}
	for original, invalid := range map[string][]string{
		`"v":1`:    {`"V":1`, `"v":0`, `"v":2`, `"v":1.0`, `"v":1e0`, `"v":"1"`, `"v":null`},
		`"plan"`:   {`"PLAN"`, `"sha256"`, `"plan "`, `false`, `null`},
		`"deps"`:   {`"Deps"`, `"dependencies"`},
		`[[],[0]]`: {`null`, `{}`, `[null,[0]]`, `[{},[0]]`, `[0,[0]]`, `[[0],[]]`},
		`[0]`:      {`[null]`, `["0"]`, `[0.0]`, `[0e0]`, `[false]`, `[[]]`, `[-0]`, `[-1]`, `[1]`, `[2]`, `[18446744073709551616]`},
		`[1,2]`:    {`null`, `{}`, `["1",2]`, `[null,2]`, `[true,2]`, `[1,0]`, `[-1,2]`, `[1,2.0]`, `[1e0,2]`, `[2147483649,2]`, `[9223372036854775808,2]`},
	} {
		for _, replacement := range invalid {
			checkPlan(t, []byte(strings.Replace(base, original, replacement, 1)), invalidPlanJSON)
		}
	}
}

func TestPlanLimits(t *testing.T) {
	checkPlan(t, planInput(t, [][]int{{}}, []int64{1}),
		`{"v":1,"ok":true,"order":[0],"dependencies":[[]],"total":1}`)
	const maxFile = 2147483648
	sizes := []int64{maxFile, maxFile, maxFile, maxFile}
	checkPlan(t, planInput(t, [][]int{{}, {}, {}, {}}, sizes),
		`{"v":1,"ok":true,"order":[0,1,2,3],"dependencies":[[],[],[],[]],"total":8589934592}`)
	checkPlan(t, planInput(t, [][]int{{}, {}, {}, {}, {}}, append(sizes, 1)), invalidPlanJSON)

	// Exercise index 63, a row with 63 parents, and a chain of depth 64.
	deps := make([][]int, 65)
	sizes = make([]int64, 65)
	for i := range deps {
		sizes[i] = 1
		deps[i] = []int{}
		for j := i + 1; j < 64; j++ {
			deps[i] = append(deps[i], j)
		}
	}
	checkPlan(t, planInput(t, deps, sizes), invalidPlanJSON)
	got := verifyPlanDAG(t, deps[:64], sizes[:64])
	for i, node := range got.Order {
		if node != 63-i || len(got.Dependencies[node]) != i {
			t.Fatalf("step %d: service %d has dependencies %v", i, node, got.Dependencies[node])
		}
	}
	deps[63] = []int{0}
	checkPlan(t, planInput(t, deps[:64], sizes[:64]), invalidPlanJSON)
}

func TestPlanRandomDAG(t *testing.T) {
	rng := rand.New(rand.NewSource(371))
	for _, density := range []int{3, 25, 80} {
		for n := 1; n <= 64; n++ {
			deps, sizes := make([][]int, n), make([]int64, n)
			permutation := rng.Perm(n)
			for step, node := range permutation {
				sizes[node] = int64(1 + rng.Intn(1<<24))
				deps[node] = []int{}
				for _, parent := range permutation[:step] {
					if rng.Intn(100) < density {
						deps[node] = append(deps[node], parent)
					}
				}
			}
			verifyPlanDAG(t, deps, sizes)
		}
	}
}

// Check each service against its parents' finish positions. Reconstruct the
// upstream set separately by DFS, without using the planner's bit masks.
func verifyPlanDAG(t *testing.T, deps [][]int, sizes []int64) planResult {
	t.Helper()
	var got planResult
	raw := plan(planInput(t, deps, sizes))
	n := len(deps)
	var total int64
	for _, size := range sizes {
		total += size
	}
	if err := json.Unmarshal(raw, &got); err != nil || !got.OK || got.Version != 1 ||
		got.Total != total || len(got.Order) != n || len(got.Dependencies) != n {
		t.Fatalf("unexpected plan for %v: %s (%v)", deps, raw, err)
	}
	position := make(map[int]int, n)
	for step, node := range got.Order {
		if _, exists := position[node]; exists || node < 0 || node >= n {
			t.Fatalf("invalid permutation %v", got.Order)
		}
		position[node] = step
	}
	for node, parents := range deps {
		ready := 0
		for _, parent := range parents {
			ready = max(ready, position[parent]+1)
		}
		if ready > position[node] {
			t.Fatalf("service %d scheduled before parent: %v", node, got.Order)
		}
		for _, other := range got.Order[ready:position[node]] {
			if other > node {
				t.Fatalf("%d was ready but %d ran first: %v", node, other, got.Order)
			}
		}
		upstream := make([]bool, n)
		var visit func(int)
		visit = func(child int) {
			for _, parent := range deps[child] {
				if !upstream[parent] {
					upstream[parent] = true
					visit(parent)
				}
			}
		}
		visit(node)
		want := []int{}
		for _, candidate := range got.Order {
			if upstream[candidate] {
				want = append(want, candidate)
			}
		}
		if actual := got.Dependencies[node]; actual == nil || !slices.Equal(actual, want) {
			t.Fatalf("dependencies[%d] = %v, want %v", node, actual, want)
		}
	}
	return got
}

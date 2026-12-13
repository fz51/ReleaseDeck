//go:build cgo

package main

import (
	"bytes"
	"sync"
	"testing"
)

func TestInvokeBoundaries(t *testing.T) {
	for _, count := range []int{0, 1, maxBytes} {
		request := bytes.Repeat([]byte{'a'}, count)
		response, status := invoke(request, maxBytes, func(value []byte) []byte { return value })
		if int(status) != count || !bytes.Equal(response, request) {
			t.Fatal("response boundary")
		}
	}
	called := false
	handler := func([]byte) []byte { called = true; return nil }
	for _, capacity := range []int{-1, maxBytes + 1} {
		if _, status := invoke(nil, capacity, handler); status != invalidArgument {
			t.Fatal("capacity")
		}
	}
	if _, status := invoke(make([]byte, maxBytes+1), maxBytes, handler); status != invalidArgument {
		t.Fatal("request")
	}
	if called {
		t.Fatal("invalid request reached core")
	}
}

func TestInvokeFailureNeverExposesPayload(t *testing.T) {
	for _, scenario := range []struct {
		capacity, size int
		want           int32
	}{
		{0, 1, insufficientOutput}, {2, 3, insufficientOutput},
		{maxBytes, maxBytes + 1, oversizedResponse},
	} {
		response, status := invoke(nil, scenario.capacity, func([]byte) []byte {
			return bytes.Repeat([]byte{'s'}, scenario.size)
		})
		if status != scenario.want || response != nil {
			t.Fatal("failure exposed response")
		}
	}
	response, status := invoke(nil, maxBytes, func([]byte) []byte { panic("private diagnostic") })
	if status != internalFailure || response != nil {
		t.Fatal("panic not contained")
	}
}

func TestInvokeConcurrentCallsHaveNoSharedBuffers(t *testing.T) {
	var workers sync.WaitGroup
	for i := 0; i < 16; i++ {
		workers.Add(1)
		go func(value byte) {
			defer workers.Done()
			request := bytes.Repeat([]byte{value}, 1024)
			response, status := invoke(request, maxBytes, func(input []byte) []byte { return bytes.Clone(input) })
			if status != 1024 || !bytes.Equal(response, request) {
				t.Error("cross-call response")
			}
		}(byte(i))
	}
	workers.Wait()
}

func TestInvokeContainsNilPanicWithLegacyRuntimeSetting(t *testing.T) {
	t.Setenv("GODEBUG", "panicnil=1")
	response, status := invoke(nil, maxBytes, func([]byte) []byte { panic(nil) })
	if status != internalFailure || response != nil {
		t.Fatal("nil panic not contained")
	}
}

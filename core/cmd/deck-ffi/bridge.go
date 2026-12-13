//go:build cgo

package main

const (
	maxBytes                 = 65536
	invalidArgument    int32 = -1
	insufficientOutput int32 = -2
	oversizedResponse  int32 = -3
	internalFailure    int32 = -4
)

// invoke 不保留请求、处理器或响应。分离为纯 Go 函数便于覆盖异常边界。
func invoke(request []byte, capacity int, handler func([]byte) []byte) (response []byte, result int32) {
	if len(request) > maxBytes || capacity < 0 || capacity > maxBytes {
		return nil, invalidArgument
	}
	completed := false
	defer func() {
		if !completed {
			_ = recover()
			response = nil
			result = internalFailure
		}
	}()
	response = handler(request)
	completed = true
	if len(response) > maxBytes {
		return nil, oversizedResponse
	}
	if len(response) > capacity {
		return nil, insufficientOutput
	}
	return response, int32(len(response))
}

package main

/*
#include <stdint.h>
*/
import "C"

import (
	"unsafe"

	"releasedeck/core"
)

// RDHandle 使用调用方提供的同步有效缓冲，不保留任何 C 指针。
// 返回非负的确切字节数；输出不以 NUL 结尾。负值时不写入输出。
// 调用方必须保证指针指向声明长度的有效可访问内存，调用期间不得修改输入。
//
//export RDHandle
func RDHandle(input *C.uint8_t, length C.int32_t, output *C.uint8_t, capacity C.int32_t) (result C.int32_t) {
	result = C.int32_t(internalFailure)
	defer func() {
		if recover() != nil {
			result = C.int32_t(internalFailure)
		}
	}()
	if length < 0 || length > maxBytes || capacity < 0 || capacity > maxBytes ||
		(length > 0 && input == nil) || (capacity > 0 && output == nil) {
		return C.int32_t(invalidArgument)
	}
	// 在 core.Handle 之前复制，允许输入/输出重叠；处理器无法保存原生地址。
	request := C.GoBytes(unsafe.Pointer(input), C.int(length))
	response, status := invoke(request, int(capacity), core.Handle)
	if status < 0 {
		return C.int32_t(status)
	}
	if status > 0 {
		copy(unsafe.Slice((*byte)(unsafe.Pointer(output)), int(status)), response)
	}
	return C.int32_t(status)
}

func main() {}

// RDTransform 接收单个有界的二进制数据帧，不保留输入、输出或会话。
// 与 RDHandle 一样允许缓冲重叠。认证失败或容量不足时不写入任何字节。
//
//export RDTransform
func RDTransform(input *C.uint8_t, length C.int32_t, output *C.uint8_t, capacity C.int32_t) (result C.int32_t) {
	result = C.int32_t(internalFailure)
	defer func() {
		if recover() != nil {
			result = C.int32_t(internalFailure)
		}
	}()
	if length <= 0 || length > core.MaxTransformInput || capacity < 0 || capacity > core.MaxTransformOutput ||
		input == nil || (capacity > 0 && output == nil) {
		return C.int32_t(invalidArgument)
	}
	request := C.GoBytes(unsafe.Pointer(input), C.int(length))
	defer clear(request)
	response, ok := core.Transform(request)
	defer clear(response)
	if !ok || len(response) == 0 || len(response) > core.MaxTransformOutput {
		return C.int32_t(invalidArgument)
	}
	if len(response) > int(capacity) {
		return C.int32_t(insufficientOutput)
	}
	copy(unsafe.Slice((*byte)(unsafe.Pointer(output)), len(response)), response)
	return C.int32_t(len(response))
}

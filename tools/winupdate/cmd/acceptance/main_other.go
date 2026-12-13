//go:build !windows

package main

import "os"

// 非 Windows 只执行不接触真实应用的单元测试。
func main() { os.Exit(1) }

func observe(dir, name, origin string) (uint32, error) { return 0, invalid }

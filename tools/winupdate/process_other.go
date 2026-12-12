//go:build !windows

package main

import (
	"errors"
	"time"
)

var errChildRunning = errors.New("无法确认新进程已退出")
var errUnsupported = errors.New("仅支持 Windows x64")

func ensureUser() error { return errUnsupported }
func watchParent(uint32, string) (func(time.Duration) error, func(), error) {
	return nil, nil, errUnsupported
}
func launchChecked(string, time.Duration) error { return errUnsupported }
func restartOld(string) error                   { return errUnsupported }

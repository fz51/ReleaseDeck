//go:build !linux && !darwin && !windows

package core

import "os"

const hashPlatformSupported = false
const hashRootedTraversal = true

func hashReadFlags() int                     { return os.O_RDONLY }
func validPlatformHashPath(path string) bool { return true }
func hashLink(info os.FileInfo) bool         { return true }
func hashChangeToken(info os.FileInfo) any   { return nil }

func hashHandleChangeToken(file *os.File) (any, error) { return nil, nil }

func hashScopedPathMatches(file *os.File, path string) (bool, error) { return true, nil }

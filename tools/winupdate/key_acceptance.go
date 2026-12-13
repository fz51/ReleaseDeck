//go:build acceptance

package main

// 只在显式 acceptance 构建中接受一次性测试公钥；正常构建不包含此变量。
var testPublicKey string

func builtInPublisherKey() string {
	if currentTag != "v0.1.0-preview-401" && currentTag != "v0.1.0-preview-402" {
		return ""
	}
	return testPublicKey
}

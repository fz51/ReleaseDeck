//go:build !acceptance

package main

// 仅允许发布者经代码审查固定正式公钥。空值关闭安装，不能用链接参数或环境覆盖。
const publisherKey = ""

func builtInPublisherKey() string { return publisherKey }

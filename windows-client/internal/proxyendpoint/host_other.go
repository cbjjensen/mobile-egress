//go:build !darwin && !windows

package proxyendpoint

const Host = "127.0.0.2"

func HTTPProxyHost() string { return Host }

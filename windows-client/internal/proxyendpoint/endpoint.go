// Package proxyendpoint defines the desktop-local application proxy endpoint.
package proxyendpoint

import (
	"net"
	"strconv"
)

const (
	SOCKSPort       = uint16(1080)
	HTTPConnectPort = uint16(1081)
)

func Address(port uint16) string {
	return net.JoinHostPort(Host, strconv.Itoa(int(port)))
}

func SOCKSAddress() string {
	return Address(SOCKSPort)
}

func HTTPConnectAddress() string {
	return Address(HTTPConnectPort)
}

// HTTPProxyAddress is the application-facing HTTP endpoint. Do not use it to
// bind a listener. Compatibility names are only for display and explicit copy.
func HTTPProxyAddress(port uint16) string {
	return net.JoinHostPort(HTTPProxyHost(), strconv.Itoa(int(port)))
}

func IP() net.IP {
	return net.ParseIP(Host)
}

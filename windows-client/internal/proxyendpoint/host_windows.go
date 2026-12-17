package proxyendpoint

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"time"

	"golang.org/x/sys/windows"
)

const (
	Host          = "127.0.0.2"
	RelayAlias    = "inevitablerelay.test"
	MaxHostsBytes = 4 << 20
)

func WindowsHostsPath() (string, error) {
	system, err := windows.GetSystemDirectory()
	if err != nil {
		return "", err
	}
	return filepath.Join(system, "drivers", "etc", "hosts"), nil
}

// ReadRelayHosts distinguishes an unused name from an existing local mapping.
// Both setup and the Client must leave ambiguous mappings alone.
func ReadRelayHosts(r io.Reader) (data []byte, mapped bool, err error) {
	data, err = io.ReadAll(io.LimitReader(r, MaxHostsBytes+1))
	if err != nil {
		return nil, false, err
	}
	if len(data) > MaxHostsBytes || bytes.IndexByte(data, 0) >= 0 {
		return nil, false, errors.New("unsupported hosts file")
	}
	for line := range strings.SplitSeq(strings.TrimPrefix(string(data), "\ufeff"), "\n") {
		line, _, _ = strings.Cut(line, "#")
		fields := strings.Fields(line)
		for i, field := range fields {
			if strings.EqualFold(strings.TrimSuffix(field, "."), RelayAlias) {
				if i == 0 || fields[0] != Host {
					return nil, false, errors.New("conflicting " + RelayAlias + " mapping")
				}
				mapped = true
			}
		}
	}
	return data, mapped, nil
}

func HTTPProxyHost() string {
	path, err := WindowsHostsPath()
	if err != nil {
		return Host
	}
	return windowsHTTPHost(path, net.DefaultResolver.LookupHost)
}

func windowsHTTPHost(path string, lookup func(context.Context, string) ([]string, error)) string {
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Size() > MaxHostsBytes {
		return Host
	}
	f, err := os.Open(path)
	if err != nil {
		return Host
	}
	_, mapped, err := ReadRelayHosts(f)
	f.Close()
	if err != nil || !mapped {
		return Host
	}
	// A hosts entry may be ignored by system policy. Only advertise the alias
	// when every address Windows returns is the exact local listener.
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	addresses, err := lookup(ctx, RelayAlias)
	if err != nil || len(addresses) == 0 {
		return Host
	}
	for _, address := range addresses {
		if address != Host {
			return Host
		}
	}
	return RelayAlias
}

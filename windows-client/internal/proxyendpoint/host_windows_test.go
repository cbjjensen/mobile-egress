package proxyendpoint

import (
	"context"
	"os"
	"path/filepath"
	"testing"
)

func TestWindowsHTTPHostRequiresLocalMappingAndExclusiveLoopbackResolution(t *testing.T) {
	const valid = "127.0.0.2 other.test INEVITABLERELAY.TEST # user's entry\r\n"
	for _, test := range []struct {
		name, hosts string
		resolved    []string
		want        string
	}{
		{"manual", valid, []string{Host}, "inevitablerelay.test"},
		{"previous alias alone", "127.0.0.2 relay.test\r\n", nil, Host},
		{"upgraded", "127.0.0.2 relay.test\r\n" + valid, []string{Host}, "inevitablerelay.test"},
		{"installed", "127.0.0.2 inevitablerelay.test # Inevitable Mobile Relay\r\n", []string{Host}, "inevitablerelay.test"},
		{"no mapping", "# 127.0.0.2 inevitablerelay.test\n127.0.0.2 inevitablerelay.test.example\n", nil, Host},
		{"other loopback", "127.0.0.1 inevitablerelay.test\n", nil, Host},
		{"conflict", valid + "192.0.2.1 other inevitablerelay.test.\n", nil, Host},
		{"unresolved", valid, []string{}, Host},
		{"redirected", valid, []string{"192.0.2.1"}, Host},
		{"ambiguous", valid, []string{Host, "::1"}, Host},
	} {
		t.Run(test.name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "hosts")
			if err := os.WriteFile(path, []byte(test.hosts), 0600); err != nil {
				t.Fatal(err)
			}
			got := windowsHTTPHost(path, func(ctx context.Context, name string) ([]string, error) {
				if _, ok := ctx.Deadline(); !ok || test.resolved == nil || name != "inevitablerelay.test" {
					t.Fatalf("unexpected lookup for %s", name)
				}
				return test.resolved, nil
			})
			if got != test.want || Address(1083) != "127.0.0.2:1083" || SOCKSAddress() != "127.0.0.2:1080" {
				t.Fatalf("HTTP host = %s, want %s, or numeric endpoint changed", got, test.want)
			}
		})
	}
}

func TestWindowsHTTPHostRechecksMappingBeforeLookup(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hosts")
	lookups := 0
	lookup := func(context.Context, string) ([]string, error) {
		lookups++
		return []string{Host}, nil
	}
	if err := os.WriteFile(path, []byte("127.0.0.2 inevitablerelay.test\r\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if windowsHTTPHost(path, lookup) != RelayAlias {
		t.Fatal("local mapping was ignored")
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if windowsHTTPHost(path, lookup) != Host || lookups != 1 {
		t.Fatal("removed mapping was reused or resolved through DNS")
	}
}

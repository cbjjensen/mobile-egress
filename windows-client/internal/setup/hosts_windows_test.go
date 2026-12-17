package setup

import (
	"os"
	"path/filepath"
	"testing"
)

func TestInstallRelayAliasPreservesExistingHosts(t *testing.T) {
	const entry = "127.0.0.2 inevitablerelay.test # Inevitable Mobile Relay"
	for _, test := range []struct{ name, before, appendText string }{
		{"empty", "", entry + "\r\n"},
		{"no final newline", "127.0.0.1 localhost", "\r\n" + entry + "\r\n"},
		{"comment", "# 192.0.2.1 inevitablerelay.test\r\n", entry + "\r\n"},
		{"LF and BOM", "\xef\xbb\xbf127.0.0.1 other.test\n", entry + "\n"},
		{"manual", "127.0.0.2 inevitablerelay.test", ""},
		{"previous manual alias", "127.0.0.2 relay.test", "\r\n" + entry + "\r\n"},
		{"previous installer", "127.0.0.2 relay.test # Inevitable Mobile Relay\r\n", entry + "\r\n"},
		{"alias", "127.0.0.2 other\tINEVITABLERELAY.TEST # user\n", ""},
		{"conflict", "192.0.2.1 inevitablerelay.test.\r\n", ""},
		{"conflicting IPv6", "127.0.0.2 inevitablerelay.test\n::1 inevitablerelay.test\n", ""},
		{"binary", "1\x002\x007\x00", ""},
	} {
		t.Run(test.name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "hosts")
			if err := os.WriteFile(path, []byte(test.before), 0600); err != nil {
				t.Fatal(err)
			}
			for range 2 {
				installRelayAlias(path)
				got, err := os.ReadFile(path)
				if err != nil || string(got) != test.before+test.appendText {
					t.Fatalf("hosts = %q, error = %v", got, err)
				}
			}
		})
	}
}

func TestInstallRelayAliasSkipsLinkedFile(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "hosts")
	other := filepath.Join(dir, "other")
	if err := os.WriteFile(other, []byte("untouched"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(other, path); err != nil {
		t.Fatal(err)
	}
	installRelayAlias(path)
	if got, err := os.ReadFile(other); err != nil || string(got) != "untouched" {
		t.Fatalf("linked file = %q, error = %v", got, err)
	}
}

func TestInstallRelayAliasCreatesMissingFileAndRespectsReadOnly(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hosts")
	installRelayAlias(path)
	if got, err := os.ReadFile(path); err != nil || string(got) != "127.0.0.2 inevitablerelay.test # Inevitable Mobile Relay\r\n" {
		t.Fatalf("new hosts = %q, error = %v", got, err)
	}
	const managed = "# managed by administrator\r\n"
	if err := os.WriteFile(path, []byte(managed), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(path, 0400); err != nil {
		t.Fatal(err)
	}
	defer os.Chmod(path, 0600)
	installRelayAlias(path)
	if got, err := os.ReadFile(path); err != nil || string(got) != managed {
		t.Fatalf("read-only hosts = %q, error = %v", got, err)
	}
}

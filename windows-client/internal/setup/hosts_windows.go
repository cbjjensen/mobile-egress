package setup

import (
	"bytes"
	"os"

	"golang.org/x/sys/windows"

	"mobile-egress/windows-client/internal/proxyendpoint"
)

// This optional compatibility change runs only after the signed installation
// commits. Managed machines can deny it and keep the numeric HTTP endpoint.
func installRelayAlias(path string) {
	name, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return
	}
	// Read and append on the same handle, excluding writers and replacement.
	// Preserve the original file, ACLs, comments, encoding and line endings.
	h, err := windows.CreateFile(name, windows.GENERIC_READ|windows.GENERIC_WRITE,
		windows.FILE_SHARE_READ, nil, windows.OPEN_ALWAYS, windows.FILE_FLAG_OPEN_REPARSE_POINT, 0)
	if err != nil {
		return
	}
	f := os.NewFile(uintptr(h), path)
	defer f.Close()
	var info windows.ByHandleFileInformation
	if windows.GetFileInformationByHandle(h, &info) != nil || info.NumberOfLinks != 1 ||
		info.FileAttributes&(windows.FILE_ATTRIBUTE_REPARSE_POINT|windows.FILE_ATTRIBUTE_DIRECTORY) != 0 {
		return
	}
	data, mapped, err := proxyendpoint.ReadRelayHosts(f)
	if err != nil || mapped {
		return
	}
	newline := "\r\n"
	if bytes.Contains(data, []byte("\n")) && !bytes.Contains(data, []byte("\r\n")) {
		newline = "\n"
	}
	entry := proxyendpoint.Host + " " + proxyendpoint.RelayAlias + " # Inevitable Mobile Relay" + newline
	if len(data) != 0 && data[len(data)-1] != '\n' {
		entry = newline + entry
	}
	if len(data)+len(entry) > proxyendpoint.MaxHostsBytes {
		return
	}
	if _, err := f.WriteString(entry); err != nil || f.Sync() != nil {
		_ = f.Truncate(int64(len(data)))
	}
}

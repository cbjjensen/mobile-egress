//go:build windows

package setup

import (
	"bytes"
	"context"
	"crypto/sha1"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"

	"mobile-egress/windows-client/internal/proxyendpoint"
)

const (
	messageBoxYesNo         = 0x00000004
	messageBoxIconWarning   = 0x00000030
	messageBoxIconError     = 0x00000010
	messageBoxTopmost       = 0x00040000
	messageBoxYes           = 6
	seeMaskNoCloseProcess   = 0x00000040
	showNormal              = 1
	waitObject0             = 0x00000000
	certEUntrustedRoot      = uint32(0x800B0109)
	trustEBadDigest         = uint32(0x80096010)
	trustENoSignature       = uint32(0x800B0100)
	trustESubjectNotTrusted = uint32(0x800B0004)
	setupTransactionName    = `Global\MobileEgressSetupTransaction`
	setupTransactionTimeout = 2 * time.Minute
	controllerStopTimeout   = 10 * time.Second
)

var (
	user32          = windows.NewLazySystemDLL("user32.dll")
	messageBoxW     = user32.NewProc("MessageBoxW")
	shell32         = windows.NewLazySystemDLL("shell32.dll")
	shellExecuteExW = shell32.NewProc("ShellExecuteExW")
	wintrust        = windows.NewLazySystemDLL("wintrust.dll")
	winVerifyTrustW = wintrust.NewProc("WinVerifyTrust")
	providerData    = wintrust.NewProc("WTHelperProvDataFromStateData")
	providerSigner  = wintrust.NewProc("WTHelperGetProvSignerFromChain")
)

type WindowsPlatform struct{}

func NewWindowsPlatform() *WindowsPlatform { return &WindowsPlatform{} }

func (platform *WindowsPlatform) AcquireSetupTransaction() (ElevatedSetupTransaction, error) {
	return acquireWindowsSetupTransaction(setupTransactionName, setupTransactionTimeout)
}

type windowsSetupTransaction struct {
	handle windows.Handle
	closed bool
}

func acquireWindowsSetupTransaction(name string, timeout time.Duration) (*windowsSetupTransaction, error) {
	if name == "" || timeout <= 0 || timeout/time.Millisecond > time.Duration(^uint32(0)) {
		return nil, errors.New("elevated setup transaction lock configuration is invalid")
	}
	namePointer, err := windows.UTF16PtrFromString(name)
	if err != nil {
		return nil, err
	}
	runtime.LockOSThread()
	handle, err := windows.CreateMutex(nil, false, namePointer)
	if err != nil && !errors.Is(err, windows.ERROR_ALREADY_EXISTS) {
		runtime.UnlockOSThread()
		return nil, err
	}
	if handle == 0 {
		runtime.UnlockOSThread()
		return nil, errors.New("create elevated setup transaction lock")
	}
	waitMilliseconds := uint32(timeout / time.Millisecond)
	if waitMilliseconds == 0 {
		waitMilliseconds = 1
	}
	status, waitErr := windows.WaitForSingleObject(handle, waitMilliseconds)
	if waitErr != nil {
		_ = windows.CloseHandle(handle)
		runtime.UnlockOSThread()
		return nil, waitErr
	}
	switch status {
	case windows.WAIT_OBJECT_0, windows.WAIT_ABANDONED:
		return &windowsSetupTransaction{handle: handle}, nil
	case uint32(windows.WAIT_TIMEOUT):
		_ = windows.CloseHandle(handle)
		runtime.UnlockOSThread()
		return nil, ErrSetupTransactionTimeout
	default:
		_ = windows.CloseHandle(handle)
		runtime.UnlockOSThread()
		return nil, errors.New("wait for elevated setup transaction lock returned an unexpected status")
	}
}

func (transaction *windowsSetupTransaction) Close() error {
	if transaction == nil || transaction.closed {
		return nil
	}
	transaction.closed = true
	var cleanupErrors []error
	if err := windows.ReleaseMutex(transaction.handle); err != nil {
		cleanupErrors = append(cleanupErrors, errors.New("release elevated setup transaction lock"))
	}
	if err := windows.CloseHandle(transaction.handle); err != nil {
		cleanupErrors = append(cleanupErrors, errors.New("close elevated setup transaction lock"))
	}
	transaction.handle = 0
	runtime.UnlockOSThread()
	return errors.Join(cleanupErrors...)
}

type elevatedProcessOperations struct {
	wait        func(windows.Handle, uint32) (uint32, error)
	getExitCode func(windows.Handle, *uint32) error
	close       func(windows.Handle) error
}

func awaitElevatedProcess(process windows.Handle, operations elevatedProcessOperations) (exitCode uint32, resultErr error) {
	if process == 0 || operations.wait == nil || operations.getExitCode == nil || operations.close == nil {
		return 0, errors.New("elevated setup process handle is unavailable")
	}
	defer func() {
		if err := operations.close(process); err != nil {
			resultErr = errors.Join(resultErr, errors.New("close elevated setup process handle"))
		}
	}()
	event, err := operations.wait(process, windows.INFINITE)
	if err != nil {
		return 0, err
	}
	if event != waitObject0 {
		return 0, errors.New("wait for elevated setup returned an unexpected status")
	}
	if err := operations.getExitCode(process, &exitCode); err != nil {
		return 0, err
	}
	return exitCode, nil
}

type windowsSetupLock struct {
	path string
	file *os.File
}

func (platform *WindowsPlatform) AcquireSetupLock(path string) (ParentSetupLock, error) {
	return acquireWindowsSetupLock(path)
}

func acquireWindowsSetupLock(path string) (*windowsSetupLock, error) {
	path = filepath.Clean(path)
	if !filepath.IsAbs(path) || !strings.EqualFold(filepath.Base(path), SetupExecutableName) {
		return nil, errors.New("setup executable path is invalid")
	}
	pathPointer, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return nil, err
	}
	handle, err := windows.CreateFile(
		pathPointer,
		windows.GENERIC_READ,
		windows.FILE_SHARE_READ,
		nil,
		windows.OPEN_EXISTING,
		windows.FILE_ATTRIBUTE_NORMAL,
		0,
	)
	runtime.KeepAlive(pathPointer)
	if err != nil {
		return nil, err
	}
	file := os.NewFile(uintptr(handle), path)
	if file == nil {
		_ = windows.CloseHandle(handle)
		return nil, errors.New("open setup elevation lock")
	}
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() {
		_ = file.Close()
		return nil, errors.New("setup executable is not a regular file")
	}
	return &windowsSetupLock{path: path, file: file}, nil
}

func (lock *windowsSetupLock) VerifyPreTrustAuthenticode(identity Identity) error {
	if lock == nil || lock.file == nil {
		return errors.New("setup elevation lock is unavailable")
	}
	status, certificateDER, timestamped, err := inspectLockedAuthenticode(lock.path, windows.Handle(lock.file.Fd()))
	if err != nil {
		return err
	}
	if status != 0 && status != certEUntrustedRoot {
		return errors.New("Windows Authenticode signature is invalid before trust")
	}
	certificateSHA1 := sha1.Sum(certificateDER)
	certificateSHA256 := sha256.Sum256(certificateDER)
	if !bytes.Equal(certificateDER, identity.DER) ||
		!strings.EqualFold(hex.EncodeToString(certificateSHA1[:]), identity.Thumbprint) ||
		colonFingerprint(certificateSHA256[:]) != identity.Fingerprint || !timestamped {
		return errors.New("Windows Authenticode signature is not exact and timestamped")
	}
	return nil
}

func (lock *windowsSetupLock) SHA256() (string, error) {
	if lock == nil || lock.file == nil {
		return "", errors.New("setup elevation lock is unavailable")
	}
	return fileSHA256(lock.file)
}

func (lock *windowsSetupLock) Close() error {
	if lock == nil || lock.file == nil {
		return nil
	}
	err := lock.file.Close()
	lock.file = nil
	return err
}

func (platform *WindowsPlatform) IsElevated() (bool, error) {
	return windows.GetCurrentProcessToken().IsElevated(), nil
}

func (platform *WindowsPlatform) Confirm(fingerprint string) (bool, error) {
	message := "Inevitable Mobile Relay Setup will trust and install software signed by this publisher certificate.\n\n" +
		"For HTTP proxy compatibility, setup will add " + proxyendpoint.RelayAlias + " for " + proxyendpoint.Host + " to the Windows hosts file if the name is unused.\n\n" +
		"It will also install Microsoft's WebView2 runtime if needed. Keep an internet connection available and wait for Inevitable Mobile Relay to open; this can take several minutes.\n\n" +
		"Optional: independently inspect Properties > Digital Signatures or use Get-AuthenticodeSignature from trusted system Windows PowerShell, and compare the signer with the SHA-256 fingerprint shared separately by the publisher.\n\n" +
		"Expected SHA-256 fingerprint (reminder only; this setup-displayed value is not identity evidence):\n" + fingerprint + "\n\n" +
		"Download setup only from the project's official GitHub Releases. Choose Yes to explicitly trust this publisher and install Inevitable Mobile Relay.\n\nContinue?"
	result, err := showMessageBox(message, "Inevitable Mobile Relay Setup", messageBoxYesNo|messageBoxIconWarning|messageBoxTopmost)
	if err != nil {
		return false, err
	}
	return result == messageBoxYes, nil
}

func (platform *WindowsPlatform) ElevateAndWait(executable, nonce string) (uint32, error) {
	if !noncePattern.MatchString(nonce) {
		return 0, errors.New("setup request nonce is invalid")
	}
	verb, err := windows.UTF16PtrFromString("runas")
	if err != nil {
		return 0, err
	}
	file, err := windows.UTF16PtrFromString(executable)
	if err != nil {
		return 0, err
	}
	parameters, err := windows.UTF16PtrFromString("--internal-elevated-install " + nonce)
	if err != nil {
		return 0, err
	}
	directory, err := windows.UTF16PtrFromString(filepath.Dir(executable))
	if err != nil {
		return 0, err
	}
	info := shellExecuteInfo{
		Mask:       seeMaskNoCloseProcess,
		Verb:       verb,
		File:       file,
		Parameters: parameters,
		Directory:  directory,
		Show:       showNormal,
	}
	info.Size = uint32(unsafe.Sizeof(info))
	result, _, callErr := shellExecuteExW.Call(uintptr(unsafe.Pointer(&info)))
	runtime.KeepAlive(info)
	if result == 0 {
		if callErr != nil && callErr != syscall.Errno(0) {
			return 0, callErr
		}
		return 0, errors.New("start elevated setup")
	}
	if info.Process == 0 {
		return 0, errors.New("elevated setup process handle is unavailable")
	}
	return awaitElevatedProcess(info.Process, elevatedProcessOperations{
		wait:        windows.WaitForSingleObject,
		getExitCode: windows.GetExitCodeProcess,
		close:       windows.CloseHandle,
	})
}

func (platform *WindowsPlatform) Launch(executable string) error {
	want := filepath.Join(InstallRoot, ControllerExecutableName)
	if !strings.EqualFold(filepath.Clean(executable), filepath.Clean(want)) {
		return errors.New("installed controller path is invalid")
	}
	if err := platform.CheckParentElevation(); err != nil {
		return err
	}
	return exec.Command(executable).Start()
}

func (platform *WindowsPlatform) VerifyPreTrustAuthenticode(path string, identity Identity) error {
	trustStatus, err := winVerifyTrustStatus(path)
	if err != nil {
		return err
	}
	output, err := inspectAuthenticode(path)
	if err != nil {
		return err
	}
	return validatePreTrustAuthenticodeResult(output, trustStatus, identity)
}

func (platform *WindowsPlatform) EnsureTrust(identity Identity) (TrustChanges, error) {
	changes := TrustChanges{}
	rootAdded, err := ensureCertificateInMachineStore("Root", identity)
	if err != nil {
		return changes, err
	}
	changes.RootAdded = rootAdded
	publisherAdded, err := ensureCertificateInMachineStore("TrustedPublisher", identity)
	if err != nil {
		return changes, err
	}
	changes.TrustedPublisherAdded = publisherAdded
	return changes, nil
}

func (platform *WindowsPlatform) RollbackTrust(identity Identity, changes TrustChanges) error {
	var rollbackErrors []error
	if changes.TrustedPublisherAdded {
		if err := removeExactCertificateFromMachineStore("TrustedPublisher", identity); err != nil {
			rollbackErrors = append(rollbackErrors, err)
		}
	}
	if changes.RootAdded {
		if err := removeExactCertificateFromMachineStore("Root", identity); err != nil {
			rollbackErrors = append(rollbackErrors, err)
		}
	}
	return errors.Join(rollbackErrors...)
}

func (platform *WindowsPlatform) VerifyAuthenticode(path string, identity Identity) error {
	trustStatus, err := winVerifyTrustStatus(path)
	if err != nil || trustStatus != 0 {
		return errors.New("Windows Authenticode trust validation failed")
	}
	output, err := inspectAuthenticode(path)
	if err != nil {
		return err
	}
	return validateAuthenticodeResult(output, identity)
}

func inspectAuthenticode(path string) ([]byte, error) {
	const script = `$ErrorActionPreference = 'Stop'
$signature = Get-AuthenticodeSignature -LiteralPath $env:MOBILE_EGRESS_SIGNATURE_PATH
$certificate = $signature.SignerCertificate
$sha256 = if ($null -eq $certificate) { '' } else {
  $hasher = [System.Security.Cryptography.SHA256]::Create()
  try { ([BitConverter]::ToString($hasher.ComputeHash($certificate.RawData))).Replace('-', '') } finally { $hasher.Dispose() }
}
$result = [ordered]@{
  status = [string]$signature.Status
  thumbprint = if ($null -eq $certificate) { '' } else { $certificate.Thumbprint }
  certificateSha256 = $sha256
  certificateBase64 = if ($null -eq $certificate) { '' } else { [Convert]::ToBase64String($certificate.RawData) }
  timestamped = $null -ne $signature.TimeStamperCertificate
}
[Console]::Out.Write(($result | ConvertTo-Json -Compress))`
	powershellPath, err := systemPowerShellPath()
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	command := exec.CommandContext(ctx, powershellPath, "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", script)
	command.Env = append(os.Environ(), "MOBILE_EGRESS_SIGNATURE_PATH="+path)
	output, err := command.Output()
	if err != nil || len(output) == 0 || len(output) > 16<<10 {
		return nil, errors.New("Windows Authenticode inspection failed")
	}
	return output, nil
}

func (platform *WindowsPlatform) Install(files []InstallFile, identity Identity) (resultErr error) {
	wantNames := installedExecutableNames
	if len(files) != len(wantNames) {
		return errors.New("install file set is invalid")
	}
	for index, name := range wantNames {
		if filepath.Base(files[index].Source) != name || !strings.EqualFold(filepath.Clean(files[index].Destination), filepath.Join(InstallRoot, name)) {
			return errors.New("install file set is invalid")
		}
	}
	ops := installTransactionOps{
		rename:             windows.Rename,
		remove:             os.Remove,
		protectRecovery:    restrictRecoveryDirectory,
		shortcutPath:       commonShortcutPath,
		controllerPath:     filepath.Join(InstallRoot, ControllerExecutableName),
		stopController:     stopInstalledController,
		createShortcut:     platform.writeShortcut,
		verifyShortcut:     verifyInstalledShortcut,
		legacyShortcutPath: legacyShortcutPath,
	}
	if clientProduct {
		service, err := prepareClientService()
		if err != nil {
			return err
		}
		defer func() { resultErr = errors.Join(resultErr, service.close(resultErr != nil)) }()
		ops.stopController = func(path string) error {
			if err := stopInstalledController(path); err != nil {
				return err
			}
			return service.stop()
		}
		ops.finalize = service.install
	}
	if err := installVerifiedFiles(files, func(path string) error {
		return platform.VerifyAuthenticode(path, identity)
	}, ops); err != nil {
		return err
	}
	if path, err := proxyendpoint.WindowsHostsPath(); clientProduct && err == nil {
		installRelayAlias(path)
	}
	return nil
}

type runningProcess struct {
	id         uint32
	executable string
}

type controllerProcessOperations struct {
	list             func(executableName string) ([]runningProcess, error)
	terminateAndWait func(processID uint32, timeout time.Duration) error
}

func stopInstalledController(path string) error {
	want := filepath.Join(InstallRoot, ControllerExecutableName)
	if !strings.EqualFold(filepath.Clean(path), filepath.Clean(want)) {
		return errors.New("installed controller path is invalid")
	}
	return stopProcessesAtPath(path, controllerProcessOperations{
		list:             listWindowsProcessesNamed,
		terminateAndWait: terminateWindowsProcessAndWait,
	})
}

func stopProcessesAtPath(path string, operations controllerProcessOperations) error {
	path = filepath.Clean(path)
	if !filepath.IsAbs(path) || operations.list == nil || operations.terminateAndWait == nil {
		return errors.New("controller process shutdown configuration is invalid")
	}
	processes, err := operations.list(filepath.Base(path))
	if err != nil {
		return fmt.Errorf("find installed controller process: %w", err)
	}
	for _, process := range processes {
		if !strings.EqualFold(filepath.Clean(process.executable), path) {
			continue
		}
		if err := operations.terminateAndWait(process.id, controllerStopTimeout); err != nil {
			return fmt.Errorf("stop installed controller process %d: %w", process.id, err)
		}
	}
	return nil
}

func listWindowsProcessesNamed(executableName string) ([]runningProcess, error) {
	if executableName == "" || filepath.Base(executableName) != executableName {
		return nil, errors.New("controller executable name is invalid")
	}
	snapshot, err := windows.CreateToolhelp32Snapshot(windows.TH32CS_SNAPPROCESS, 0)
	if err != nil {
		return nil, err
	}
	defer windows.CloseHandle(snapshot)

	entry := windows.ProcessEntry32{Size: uint32(unsafe.Sizeof(windows.ProcessEntry32{}))}
	err = windows.Process32First(snapshot, &entry)
	if errors.Is(err, windows.ERROR_NO_MORE_FILES) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	processes := make([]runningProcess, 0, 1)
	for {
		if strings.EqualFold(windows.UTF16ToString(entry.ExeFile[:]), executableName) {
			executable, queryErr := windowsProcessExecutable(entry.ProcessID)
			if queryErr == nil {
				processes = append(processes, runningProcess{id: entry.ProcessID, executable: executable})
			} else if !errors.Is(queryErr, windows.ERROR_INVALID_PARAMETER) {
				return nil, fmt.Errorf("inspect controller process %d: %w", entry.ProcessID, queryErr)
			}
		}
		err = windows.Process32Next(snapshot, &entry)
		if errors.Is(err, windows.ERROR_NO_MORE_FILES) {
			break
		}
		if err != nil {
			return nil, err
		}
	}
	return processes, nil
}

func windowsProcessExecutable(processID uint32) (result string, resultErr error) {
	handle, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, processID)
	if err != nil {
		return "", err
	}
	defer func() {
		if err := windows.CloseHandle(handle); err != nil {
			resultErr = errors.Join(resultErr, errors.New("close controller process query handle"))
		}
	}()
	buffer := make([]uint16, 32768)
	size := uint32(len(buffer))
	if err := windows.QueryFullProcessImageName(handle, 0, &buffer[0], &size); err != nil {
		return "", err
	}
	if size == 0 || size > uint32(len(buffer)) {
		return "", errors.New("controller process executable path is invalid")
	}
	return windows.UTF16ToString(buffer[:size]), nil
}

func terminateWindowsProcessAndWait(processID uint32, timeout time.Duration) (resultErr error) {
	if processID == 0 || timeout <= 0 || timeout/time.Millisecond > time.Duration(^uint32(0)) {
		return errors.New("controller process stop request is invalid")
	}
	handle, err := windows.OpenProcess(windows.PROCESS_TERMINATE|windows.SYNCHRONIZE, false, processID)
	if errors.Is(err, windows.ERROR_INVALID_PARAMETER) {
		return nil
	}
	if err != nil {
		return err
	}
	defer func() {
		if err := windows.CloseHandle(handle); err != nil {
			resultErr = errors.Join(resultErr, errors.New("close controller process stop handle"))
		}
	}()
	if err := windows.TerminateProcess(handle, 0); err != nil {
		status, waitErr := windows.WaitForSingleObject(handle, 0)
		if waitErr == nil && status == windows.WAIT_OBJECT_0 {
			return nil
		}
		return err
	}
	waitMilliseconds := uint32(timeout / time.Millisecond)
	if waitMilliseconds == 0 {
		waitMilliseconds = 1
	}
	status, err := windows.WaitForSingleObject(handle, waitMilliseconds)
	if err != nil {
		return err
	}
	switch status {
	case windows.WAIT_OBJECT_0:
		return nil
	case uint32(windows.WAIT_TIMEOUT):
		return errors.New("installed controller did not exit before the update timeout")
	default:
		return errors.New("wait for installed controller returned an unexpected status")
	}
}

func restrictRecoveryDirectory(path string) error {
	windowsDirectory, err := windows.GetSystemWindowsDirectory()
	if err != nil {
		return err
	}
	icaclsPath := filepath.Join(windowsDirectory, "System32", "icacls.exe")
	return restrictRecoveryDirectoryWith(icaclsPath, path, func(executable string, arguments ...string) error {
		return exec.Command(executable, arguments...).Run()
	})
}

func restrictRecoveryDirectoryWith(icaclsPath, path string, run func(string, ...string) error) error {
	if icaclsPath == "" || path == "" || run == nil {
		return errors.New("installation recovery ACL configuration is invalid")
	}
	if err := run(
		icaclsPath,
		path,
		"/inheritance:r",
		"/grant:r",
		"*S-1-5-18:(OI)(CI)F",
		"*S-1-5-32-544:(OI)(CI)F",
	); err != nil {
		return errors.New("restrict installation recovery backup")
	}
	return nil
}

func (platform *WindowsPlatform) writeShortcut(controllerPath string) error {
	want := filepath.Join(InstallRoot, ControllerExecutableName)
	if !strings.EqualFold(filepath.Clean(controllerPath), filepath.Clean(want)) {
		return errors.New("shortcut target is invalid")
	}
	const script = `$ErrorActionPreference = 'Stop'
$shortcutPath = $env:MOBILE_EGRESS_SHORTCUT
$targetPath = $env:MOBILE_EGRESS_SHORTCUT_TARGET
$shell = New-Object -ComObject WScript.Shell
$shortcut = $shell.CreateShortcut($shortcutPath)
$shortcut.TargetPath = $targetPath
$shortcut.WorkingDirectory = [System.IO.Path]::GetDirectoryName($targetPath)
$shortcut.Description = 'Inevitable Mobile Relay'
$shortcut.Save()`
	powershellPath, err := systemPowerShellPath()
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	command := exec.CommandContext(ctx, powershellPath, "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", script)
	command.Env = append(os.Environ(), "MOBILE_EGRESS_SHORTCUT="+commonShortcutPath, "MOBILE_EGRESS_SHORTCUT_TARGET="+want)
	if err := command.Run(); err != nil {
		return errors.New("write Start Menu shortcut")
	}
	if _, err := os.Stat(commonShortcutPath); err != nil {
		return errors.New("verify Start Menu shortcut")
	}
	return nil
}

// A familiar filename does not establish ownership. Read the link's exact
// destination and launch settings before backing up or replacing either name.
func verifyInstalledShortcut(path, target string) error {
	const script = `$ErrorActionPreference = 'Stop'
$shell = New-Object -ComObject WScript.Shell
$shortcut = $shell.CreateShortcut($env:MOBILE_EGRESS_SHORTCUT)
$target = $env:MOBILE_EGRESS_SHORTCUT_TARGET
if ($shortcut.TargetPath -ine $target -or $shortcut.WorkingDirectory -ine [System.IO.Path]::GetDirectoryName($target) -or $shortcut.Arguments -cne '') { exit 1 }`
	powershellPath, err := systemPowerShellPath()
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	command := exec.CommandContext(ctx, powershellPath, "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", script)
	command.Env = append(os.Environ(), "MOBILE_EGRESS_SHORTCUT="+path, "MOBILE_EGRESS_SHORTCUT_TARGET="+target)
	if err := command.Run(); err != nil {
		return errors.New("Start Menu name is occupied by an unrecognized shortcut; preserve it and resolve the conflict before retrying setup")
	}
	return nil
}

func (platform *WindowsPlatform) ShowError(err error) {
	if err == nil {
		return
	}
	_, _ = showMessageBox(err.Error(), "Inevitable Mobile Relay Setup", messageBoxIconError|messageBoxTopmost)
}

type shellExecuteInfo struct {
	Size       uint32
	Mask       uint32
	Window     windows.Handle
	Verb       *uint16
	File       *uint16
	Parameters *uint16
	Directory  *uint16
	Show       int32
	Instance   windows.Handle
	IDList     unsafe.Pointer
	Class      *uint16
	ClassKey   windows.Handle
	HotKey     uint32
	Icon       windows.Handle
	Process    windows.Handle
}

type authenticodeResult struct {
	Status            string `json:"status"`
	Thumbprint        string `json:"thumbprint"`
	CertificateSHA256 string `json:"certificateSha256"`
	CertificateBase64 string `json:"certificateBase64"`
	Timestamped       bool   `json:"timestamped"`
}

func validatePreTrustAuthenticodeResult(raw []byte, trustStatus uint32, identity Identity) error {
	result, err := parseAuthenticodeResult(raw)
	if err != nil {
		return err
	}
	switch trustStatus {
	case 0:
		if result.Status != "Valid" {
			return errors.New("Windows Authenticode status does not match valid trust")
		}
	case certEUntrustedRoot:
		// Windows PowerShell 5.1 maps CERT_E_UNTRUSTEDROOT to UnknownError.
		// The independent native result above, not that broad label, limits
		// this exception to an untrusted root. Still require the exact signed
		// certificate and timestamp below, and Valid after installing trust.
		if result.Status != "NotTrusted" && result.Status != "UnknownError" {
			return errors.New("Windows Authenticode status is not the precise untrusted-root condition")
		}
	default:
		return errors.New("Windows Authenticode signature is invalid before trust")
	}
	return validateSignerIdentity(result, identity)
}

func validateAuthenticodeResult(raw []byte, identity Identity) error {
	result, err := parseAuthenticodeResult(raw)
	if err != nil {
		return err
	}
	if result.Status != "Valid" {
		return errors.New("Windows Authenticode status is not Valid")
	}
	return validateSignerIdentity(result, identity)
}

func parseAuthenticodeResult(raw []byte) (authenticodeResult, error) {
	var result authenticodeResult
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&result); err != nil {
		return authenticodeResult{}, errors.New("Windows Authenticode result is invalid")
	}
	if err := decoder.Decode(&struct{}{}); !errors.Is(err, io.EOF) {
		return authenticodeResult{}, errors.New("Windows Authenticode result is invalid")
	}
	return result, nil
}

func validateSignerIdentity(result authenticodeResult, identity Identity) error {
	certificateDER, err := base64.StdEncoding.DecodeString(result.CertificateBase64)
	if err != nil || !bytes.Equal(certificateDER, identity.DER) {
		return errors.New("Windows Authenticode signer certificate does not match")
	}
	certificateHash := sha256.Sum256(certificateDER)
	if !strings.EqualFold(result.Thumbprint, identity.Thumbprint) ||
		!strings.EqualFold(result.CertificateSHA256, hex.EncodeToString(certificateHash[:])) || !result.Timestamped {
		return errors.New("Windows Authenticode signature is not valid, exact, and timestamped")
	}
	return nil
}

type winTrustFileInfo struct {
	Size         uint32
	FilePath     *uint16
	File         windows.Handle
	KnownSubject *windows.GUID
}

type winTrustData struct {
	Size               uint32
	PolicyCallbackData unsafe.Pointer
	SIPClientData      unsafe.Pointer
	UIChoice           uint32
	RevocationChecks   uint32
	UnionChoice        uint32
	File               *winTrustFileInfo
	StateAction        uint32
	StateData          windows.Handle
	URLReference       *uint16
	ProviderFlags      uint32
	UIContext          uint32
	SignatureSettings  unsafe.Pointer
}

type cryptProviderCert struct {
	Size                uint32
	Certificate         *windows.CertContext
	Commercial          int32
	TrustedRoot         int32
	SelfSigned          int32
	TestCertificate     int32
	RevokedReason       uint32
	Confidence          uint32
	Error               uint32
	TrustListContext    unsafe.Pointer
	TrustListSignerCert int32
	CTLContext          unsafe.Pointer
	CTLError            uint32
	IsCyclic            int32
	ChainElement        unsafe.Pointer
}

type cryptProviderSigner struct {
	Size               uint32
	VerifyAsOf         windows.Filetime
	CertificateCount   uint32
	Certificates       *cryptProviderCert
	SignerType         uint32
	SignerInfo         unsafe.Pointer
	Error              uint32
	CounterSignerCount uint32
	CounterSigners     *cryptProviderSigner
	ChainContext       unsafe.Pointer
}

func inspectLockedAuthenticode(path string, handle windows.Handle) (status uint32, certificateDER []byte, timestamped bool, resultErr error) {
	if handle == 0 || handle == windows.InvalidHandle {
		return 0, nil, false, errors.New("setup elevation lock handle is invalid")
	}
	if err := winVerifyTrustW.Find(); err != nil {
		return 0, nil, false, err
	}
	if err := providerData.Find(); err != nil {
		return 0, nil, false, err
	}
	if err := providerSigner.Find(); err != nil {
		return 0, nil, false, err
	}
	pathPointer, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return 0, nil, false, err
	}
	fileInfo := winTrustFileInfo{FilePath: pathPointer, File: handle}
	fileInfo.Size = uint32(unsafe.Sizeof(fileInfo))
	data := winTrustData{UIChoice: 2, UnionChoice: 1, File: &fileInfo, StateAction: windows.WTD_STATEACTION_VERIFY}
	data.Size = uint32(unsafe.Sizeof(data))
	action := windows.GUID{Data1: 0x00AAC56B, Data2: 0xCD44, Data3: 0x11D0, Data4: [8]byte{0x8C, 0xC2, 0x00, 0xC0, 0x4F, 0xC2, 0x95, 0xEE}}
	verificationStatus, _, _ := winVerifyTrustW.Call(0, uintptr(unsafe.Pointer(&action)), uintptr(unsafe.Pointer(&data)))
	status = uint32(verificationStatus)
	defer func() {
		data.StateAction = windows.WTD_STATEACTION_CLOSE
		closeStatus, _, _ := winVerifyTrustW.Call(0, uintptr(unsafe.Pointer(&action)), uintptr(unsafe.Pointer(&data)))
		if closeStatus != 0 && resultErr == nil {
			resultErr = errors.New("close Windows Authenticode verification state")
		}
		runtime.KeepAlive(pathPointer)
		runtime.KeepAlive(fileInfo)
		runtime.KeepAlive(data)
	}()
	provider, _, _ := providerData.Call(uintptr(data.StateData))
	if provider == 0 {
		return status, nil, false, errors.New("Windows Authenticode provider state is unavailable")
	}
	signerPointer, _, _ := providerSigner.Call(provider, 0, 0, 0)
	if signerPointer == 0 {
		return status, nil, false, errors.New("Windows Authenticode signer is unavailable")
	}
	signer := cryptProviderSignerFromAddress(signerPointer)
	if signer.CertificateCount == 0 || signer.Certificates == nil || signer.Certificates.Certificate == nil {
		return status, nil, false, errors.New("Windows Authenticode signer certificate is unavailable")
	}
	certificate := signer.Certificates.Certificate
	if certificate.EncodedCert == nil || certificate.Length == 0 || certificate.Length > 16<<10 {
		return status, nil, false, errors.New("Windows Authenticode signer certificate is invalid")
	}
	certificateDER = append([]byte(nil), unsafe.Slice(certificate.EncodedCert, certificate.Length)...)
	counterSignerPointer, _, _ := providerSigner.Call(provider, 0, 1, 0)
	timestamped = counterSignerPointer != 0
	return status, certificateDER, timestamped, nil
}

func cryptProviderSignerFromAddress(address uintptr) *cryptProviderSigner {
	var signer *cryptProviderSigner
	*(*uintptr)(unsafe.Pointer(&signer)) = address
	return signer
}

func winVerifyTrustStatus(path string) (uint32, error) {
	if err := winVerifyTrustW.Find(); err != nil {
		return 0, err
	}
	pathPointer, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return 0, err
	}
	fileInfo := winTrustFileInfo{FilePath: pathPointer}
	fileInfo.Size = uint32(unsafe.Sizeof(fileInfo))
	data := winTrustData{UIChoice: 2, UnionChoice: 1, File: &fileInfo}
	data.Size = uint32(unsafe.Sizeof(data))
	action := windows.GUID{Data1: 0x00AAC56B, Data2: 0xCD44, Data3: 0x11D0, Data4: [8]byte{0x8C, 0xC2, 0x00, 0xC0, 0x4F, 0xC2, 0x95, 0xEE}}
	status, _, _ := winVerifyTrustW.Call(0, uintptr(unsafe.Pointer(&action)), uintptr(unsafe.Pointer(&data)))
	runtime.KeepAlive(pathPointer)
	runtime.KeepAlive(fileInfo)
	runtime.KeepAlive(data)
	return uint32(status), nil
}

type installTransactionOps struct {
	finalize           func() error
	rename             func(oldPath, newPath string) error
	remove             func(path string) error
	removeAll          func(path string) error
	protectRecovery    func(path string) error
	shortcutPath       string
	controllerPath     string
	stopController     func(controllerPath string) error
	createShortcut     func(controllerPath string) error
	verifyShortcut     func(shortcutPath, controllerPath string) error
	legacyShortcutPath string
}

type installFileBackup struct {
	destination string
	backup      string
	existed     bool
}

func installVerifiedFiles(files []InstallFile, verify func(string) error, operationOptions ...installTransactionOps) error {
	if len(files) == 0 || verify == nil {
		return errors.New("verified install file set is invalid")
	}
	if len(operationOptions) > 1 {
		return errors.New("verified install operations are invalid")
	}
	operations := installTransactionOps{rename: windows.Rename, remove: os.Remove, removeAll: os.RemoveAll}
	if len(operationOptions) == 1 {
		operations = operationOptions[0]
	}
	if operations.rename == nil || operations.remove == nil ||
		(operations.legacyShortcutPath != "" && operations.verifyShortcut == nil) ||
		((operations.shortcutPath == "") != (operations.controllerPath == "")) ||
		((operations.shortcutPath == "") != (operations.stopController == nil)) ||
		((operations.shortcutPath == "") != (operations.createShortcut == nil)) {
		return errors.New("verified install operations are invalid")
	}
	if operations.protectRecovery == nil {
		operations.protectRecovery = func(string) error { return nil }
	}
	if operations.removeAll == nil {
		operations.removeAll = os.RemoveAll
	}
	destinationRoot := filepath.Dir(files[0].Destination)
	for _, file := range files {
		if filepath.Dir(file.Destination) != destinationRoot || filepath.Base(file.Source) != filepath.Base(file.Destination) {
			return errors.New("verified install file set is invalid")
		}
	}
	if err := os.MkdirAll(destinationRoot, 0o755); err != nil {
		return err
	}
	stagingRoot, err := os.MkdirTemp(destinationRoot, ".mobile-egress-staging-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(stagingRoot)

	type stagedFile struct {
		path        string
		destination string
	}
	staged := make([]stagedFile, 0, len(files))
	for _, file := range files {
		source, err := os.Open(filepath.Clean(file.Source))
		if err != nil {
			return err
		}
		info, err := source.Stat()
		if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 || info.Size() > 512<<20 {
			source.Close()
			return errors.New("signed install source size is invalid")
		}
		stagedPath := filepath.Join(stagingRoot, filepath.Base(file.Destination))
		destination, err := os.OpenFile(stagedPath, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
		if err != nil {
			source.Close()
			return err
		}
		written, copyErr := io.Copy(destination, source)
		source.Close()
		if copyErr == nil && written != info.Size() {
			copyErr = errors.New("signed install source changed while copying")
		}
		if copyErr == nil {
			copyErr = destination.Sync()
		}
		if closeErr := destination.Close(); copyErr == nil {
			copyErr = closeErr
		}
		if copyErr != nil {
			return copyErr
		}
		staged = append(staged, stagedFile{path: stagedPath, destination: file.Destination})
	}
	for _, file := range staged {
		if err := verify(file.path); err != nil {
			return err
		}
	}
	// Reject conflicting objects before stopping the service or changing files.
	shortcutPaths := []string{operations.shortcutPath, operations.legacyShortcutPath}
	for _, path := range shortcutPaths {
		if path == "" {
			continue
		}
		info, statErr := os.Lstat(path)
		if os.IsNotExist(statErr) {
			continue
		}
		if statErr != nil {
			return statErr
		}
		if !info.Mode().IsRegular() {
			return errors.New("Start Menu shortcut is not a regular file")
		}
		if operations.verifyShortcut != nil {
			if err := operations.verifyShortcut(path, operations.controllerPath); err != nil {
				return err
			}
		}
	}
	if operations.stopController != nil {
		if err := operations.stopController(operations.controllerPath); err != nil {
			return fmt.Errorf("stop installed controller before update: %w", err)
		}
	}

	backupRoot, err := os.MkdirTemp(destinationRoot, ".mobile-egress-backup-")
	if err != nil {
		return err
	}
	if err := operations.protectRecovery(backupRoot); err != nil {
		_ = operations.removeAll(backupRoot)
		return err
	}
	backups := make([]installFileBackup, 0, len(staged))
	rollback := func(cause error, promoted []string, shortcutBackup string, shortcutExisted, shortcutAttempted bool) error {
		return rollbackInstall(cause, operations, backups, promoted, shortcutBackup, shortcutExisted, shortcutAttempted, backupRoot)
	}
	for _, file := range staged {
		backup := installFileBackup{destination: file.destination, backup: filepath.Join(backupRoot, filepath.Base(file.destination))}
		info, statErr := os.Lstat(file.destination)
		switch {
		case statErr == nil:
			if !info.Mode().IsRegular() {
				return rollback(errors.New("installed destination is not a regular file"), nil, "", false, false)
			}
			if err := operations.rename(file.destination, backup.backup); err != nil {
				return rollback(err, nil, "", false, false)
			}
			backup.existed = true
		case !os.IsNotExist(statErr):
			return rollback(statErr, nil, "", false, false)
		}
		backups = append(backups, backup)
	}
	if operations.legacyShortcutPath != "" {
		path := operations.legacyShortcutPath
		if info, err := os.Lstat(path); err == nil {
			if !info.Mode().IsRegular() {
				return rollback(errors.New("legacy Start Menu shortcut changed during setup"), nil, "", false, false)
			}
			if operations.verifyShortcut != nil {
				if err := operations.verifyShortcut(path, operations.controllerPath); err != nil {
					return rollback(err, nil, "", false, false)
				}
			}
			backup := installFileBackup{destination: path, backup: filepath.Join(backupRoot, "legacy-shortcut.lnk"), existed: true}
			if err := operations.rename(path, backup.backup); err != nil {
				return rollback(err, nil, "", false, false)
			}
			backups = append(backups, backup)
		} else if !os.IsNotExist(err) {
			return rollback(err, nil, "", false, false)
		}
	}

	shortcutBackup := ""
	shortcutExisted := false
	if operations.createShortcut != nil {
		info, statErr := os.Lstat(operations.shortcutPath)
		switch {
		case statErr == nil:
			if !info.Mode().IsRegular() {
				return rollback(errors.New("Start Menu shortcut is not a regular file"), nil, "", false, false)
			}
			if operations.verifyShortcut != nil {
				if err := operations.verifyShortcut(operations.shortcutPath, operations.controllerPath); err != nil {
					return rollback(err, nil, "", false, false)
				}
			}
			shortcutBackup = filepath.Join(backupRoot, filepath.Base(operations.shortcutPath))
			if err := operations.rename(operations.shortcutPath, shortcutBackup); err != nil {
				return rollback(err, nil, "", false, false)
			}
			shortcutExisted = true
		case !os.IsNotExist(statErr):
			return rollback(statErr, nil, "", false, false)
		}
	}

	promoted := make([]string, 0, len(staged))
	for _, file := range staged {
		if err := operations.rename(file.path, file.destination); err != nil {
			return rollback(err, promoted, shortcutBackup, shortcutExisted, false)
		}
		promoted = append(promoted, file.destination)
	}
	if operations.createShortcut != nil {
		if err := operations.createShortcut(operations.controllerPath); err != nil {
			return rollback(err, promoted, shortcutBackup, shortcutExisted, true)
		}
	}
	if operations.finalize != nil {
		if err := operations.finalize(); err != nil {
			return rollback(err, promoted, shortcutBackup, shortcutExisted, operations.createShortcut != nil)
		}
	}
	_ = operations.removeAll(backupRoot)
	return nil
}

func rollbackInstall(cause error, operations installTransactionOps, backups []installFileBackup, promoted []string, shortcutBackup string, shortcutExisted, shortcutAttempted bool, backupRoot string) error {
	var rollbackErrors []error
	if operations.createShortcut != nil {
		if shortcutAttempted {
			if err := operations.remove(operations.shortcutPath); err != nil && !os.IsNotExist(err) {
				rollbackErrors = append(rollbackErrors, err)
			}
		}
		if shortcutExisted {
			if err := operations.rename(shortcutBackup, operations.shortcutPath); err != nil {
				rollbackErrors = append(rollbackErrors, err)
			}
		}
	}
	for index := len(promoted) - 1; index >= 0; index-- {
		if err := operations.remove(promoted[index]); err != nil && !os.IsNotExist(err) {
			rollbackErrors = append(rollbackErrors, err)
		}
	}
	for index := len(backups) - 1; index >= 0; index-- {
		if backups[index].existed {
			if err := operations.rename(backups[index].backup, backups[index].destination); err != nil {
				rollbackErrors = append(rollbackErrors, err)
			}
		}
	}
	if len(rollbackErrors) > 0 {
		return errors.Join(cause, ErrInstallRollback, fmt.Errorf("roll back installation: %w", errors.Join(rollbackErrors...)))
	}
	if err := operations.removeAll(backupRoot); err != nil {
		return errors.Join(cause, errors.New("remove restored installation backup"))
	}
	return cause
}

func ensureCertificateInMachineStore(storeName string, identity Identity) (bool, error) {
	store, err := openMachineStore(storeName)
	if err != nil {
		return false, err
	}
	defer windows.CertCloseStore(store, 0)
	existing, err := findCertificate(store, identity)
	if err != nil {
		return false, err
	}
	if existing != nil {
		defer windows.CertFreeCertificateContext(existing)
		if !certificateContextMatches(existing, identity.DER) {
			return false, errors.New("certificate store contains a conflicting publisher thumbprint")
		}
		return false, nil
	}
	context, err := windows.CertCreateCertificateContext(windows.X509_ASN_ENCODING, &identity.DER[0], uint32(len(identity.DER)))
	if err != nil {
		return false, err
	}
	defer windows.CertFreeCertificateContext(context)
	if err := windows.CertAddCertificateContextToStore(store, context, windows.CERT_STORE_ADD_NEW, nil); err != nil {
		return false, err
	}
	return true, nil
}

func removeExactCertificateFromMachineStore(storeName string, identity Identity) error {
	store, err := openMachineStore(storeName)
	if err != nil {
		return err
	}
	defer windows.CertCloseStore(store, 0)
	context, err := findCertificate(store, identity)
	if err != nil || context == nil {
		return err
	}
	if !certificateContextMatches(context, identity.DER) {
		windows.CertFreeCertificateContext(context)
		return errors.New("refusing to remove a non-matching certificate")
	}
	return windows.CertDeleteCertificateFromStore(context)
}

func openMachineStore(storeName string) (windows.Handle, error) {
	name, err := windows.UTF16PtrFromString(storeName)
	if err != nil {
		return 0, err
	}
	return windows.CertOpenStore(
		windows.CERT_STORE_PROV_SYSTEM,
		0,
		0,
		windows.CERT_SYSTEM_STORE_LOCAL_MACHINE|windows.CERT_STORE_OPEN_EXISTING_FLAG,
		uintptr(unsafe.Pointer(name)),
	)
}

func findCertificate(store windows.Handle, identity Identity) (*windows.CertContext, error) {
	thumbprint := sha1.Sum(identity.DER)
	blob := windows.CryptHashBlob{Size: uint32(len(thumbprint)), Data: &thumbprint[0]}
	context, err := windows.CertFindCertificateInStore(
		store,
		windows.X509_ASN_ENCODING|windows.PKCS_7_ASN_ENCODING,
		0,
		windows.CERT_FIND_SHA1_HASH,
		unsafe.Pointer(&blob),
		nil,
	)
	if err != nil {
		if errors.Is(err, syscall.Errno(windows.CRYPT_E_NOT_FOUND)) {
			return nil, nil
		}
		return nil, err
	}
	return context, nil
}

func certificateContextMatches(context *windows.CertContext, der []byte) bool {
	if context == nil || context.EncodedCert == nil || context.Length != uint32(len(der)) {
		return false
	}
	return bytes.Equal(unsafe.Slice(context.EncodedCert, context.Length), der)
}

func systemPowerShellPath() (string, error) {
	windowsDirectory, err := windows.GetSystemWindowsDirectory()
	if err != nil {
		return "", err
	}
	path := filepath.Join(windowsDirectory, "System32", "WindowsPowerShell", "v1.0", "powershell.exe")
	if _, err := os.Stat(path); err != nil {
		return "", errors.New("system Windows PowerShell is unavailable")
	}
	return path, nil
}

func showMessageBox(message, caption string, flags uint32) (uintptr, error) {
	messagePointer, err := windows.UTF16PtrFromString(message)
	if err != nil {
		return 0, err
	}
	captionPointer, err := windows.UTF16PtrFromString(caption)
	if err != nil {
		return 0, err
	}
	result, _, callErr := messageBoxW.Call(0, uintptr(unsafe.Pointer(messagePointer)), uintptr(unsafe.Pointer(captionPointer)), uintptr(flags))
	if result == 0 && callErr != nil && callErr != syscall.Errno(0) {
		return 0, callErr
	}
	return result, nil
}

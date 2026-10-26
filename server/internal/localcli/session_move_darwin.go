package localcli

import "golang.org/x/sys/unix"

// cloneFile makes an APFS copy-on-write clone that shares the source's blocks.
func cloneFile(source, destination string) error {
	return unix.Clonefile(source, destination, unix.CLONE_NOFOLLOW)
}

package localcli

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"syscall"
	"time"
)

// codexWriterLock holds Codex's own per-thread writer locks in one home, the
// same files Codex 0.163 uses (rollout/src/writer_lock.rs): the blocking
// thread-writer-locks/.coordination.lock guards creating and removing
// <thread>.lock, and an exclusive flock on <thread>.lock is the active writer.
// Holding them keeps Codex from writing or compressing these rollouts while
// Camp copies them.
type codexWriterLock struct {
	directory string
	files     map[string]*os.File
}

var errCodexWriterBusy = errors.New("This session or one of its subagents is open in Codex. Close it there before moving it")

func lockCodexWriters(ctx context.Context, home string, ids []string) (*codexWriterLock, error) {
	directory := filepath.Join(home, "thread-writer-locks")
	if err := os.MkdirAll(directory, 0700); err != nil {
		return nil, errors.New("Codex session ownership could not be verified")
	}
	coordination, err := lockCodexCoordination(ctx, directory)
	if err != nil {
		return nil, err
	}
	defer coordination.Close()
	l := &codexWriterLock{directory: directory, files: map[string]*os.File{}}
	for _, id := range ids {
		file, err := os.OpenFile(filepath.Join(directory, id+".lock"), os.O_RDWR|os.O_CREATE|syscall.O_NOFOLLOW, 0600)
		if err == nil {
			err = syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
			if err != nil {
				file.Close()
			}
		}
		if err != nil {
			l.unlock(true)
			if errors.Is(err, syscall.EWOULDBLOCK) || errors.Is(err, syscall.EAGAIN) {
				return nil, errCodexWriterBusy
			}
			return nil, errors.New("Codex session ownership could not be verified")
		}
		l.files[id] = file
	}
	return l, nil
}

func lockCodexCoordination(ctx context.Context, directory string) (*os.File, error) {
	file, err := os.OpenFile(filepath.Join(directory, ".coordination.lock"), os.O_RDWR|os.O_CREATE|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return nil, errors.New("Codex session ownership could not be verified")
	}
	deadline := time.Now().Add(10 * time.Second)
	for {
		err = syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
		if err == nil {
			return file, nil
		}
		if !errors.Is(err, syscall.EWOULDBLOCK) && !errors.Is(err, syscall.EAGAIN) || time.Now().After(deadline) {
			file.Close()
			return nil, errors.New("Codex session ownership could not be verified. Try again")
		}
		select {
		case <-ctx.Done():
			file.Close()
			return nil, ctx.Err()
		case <-time.After(25 * time.Millisecond):
		}
	}
}

// release removes the lock files under the coordination lock, as Codex does.
func (l *codexWriterLock) release() {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	coordination, err := lockCodexCoordination(ctx, l.directory)
	l.unlock(err == nil)
	if coordination != nil {
		coordination.Close()
	}
}

func (l *codexWriterLock) unlock(remove bool) {
	for id, file := range l.files {
		file.Close()
		if remove {
			_ = os.Remove(filepath.Join(l.directory, id+".lock"))
		}
	}
	l.files = nil
}

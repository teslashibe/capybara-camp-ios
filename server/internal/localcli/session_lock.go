package localcli

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"path/filepath"
	"syscall"

	"github.com/google/uuid"
)

// Conversations and transfer verification use the same process-held locks.
// Empty files are ordinary process locks. A transfer marker also blocks a new
// conversation after process exit until an authenticated handoff is reconciled.
// A move marker blocks the copy a session move left behind, for good.
type sessionLocks struct {
	directory string
	files     map[string]*os.File
}

func (a *App) sessionLocks() (*sessionLocks, error) {
	if err := os.MkdirAll(a.Config.Support, 0700); err != nil {
		return nil, errors.New("Could not open Camp's local state")
	}
	return &sessionLocks{directory: a.Config.Support, files: map[string]*os.File{}}, nil
}

func (l *sessionLocks) close() {
	for _, file := range l.files {
		_ = file.Close()
	}
	l.files = nil
}

func (l *sessionLocks) acquire(key string) error {
	return l.acquireForHandoff(key, "")
}

func (l *sessionLocks) acquireForHandoff(key, handoff string) error {
	digest := sha256.Sum256([]byte(key))
	return l.acquireFile(key, hex.EncodeToString(digest[:]), handoff)
}

func (l *sessionLocks) acquireFile(key, digest, handoff string) error {
	return l.acquireFileFor(key, digest, handoff, "")
}

// anyMove lets a move destination take a lock that an earlier move fenced:
// moving a session back makes that copy current again.
const anyMove = "*"

// acquireForMove takes a lock that may carry this move's own marker (a
// re-run), or any move marker with anyMove. Transfer markers always block.
func (l *sessionLocks) acquireForMove(key, move string) error {
	digest := sha256.Sum256([]byte(key))
	return l.acquireFileFor(key, hex.EncodeToString(digest[:]), "", move)
}

var errSessionMoved = errors.New("This session moved to another account. Continue it there")

func (l *sessionLocks) acquireFileFor(key, digest, handoff, move string) error {
	if file := l.files[key]; file != nil {
		if moved := readMoveFence(file); moved != "" {
			if move != anyMove && moved != move {
				return errSessionMoved
			}
			return nil
		}
		fence, err := readTransferFence(file)
		if err != nil || (fence != "" && fence != handoff) {
			return errors.New("This local session is held for a cloud transfer")
		}
		return nil
	}
	path := filepath.Join(l.directory, "run-"+digest+".lock")
	file, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0600)
	if err != nil {
		return errors.New("Could not acquire the local session lock")
	}
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() || !ownedByUser(info) || info.Mode().Perm()&0077 != 0 {
		file.Close()
		return errors.New("The local session lock is not private to this user")
	}
	if err := syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		file.Close()
		return errors.New("This session is already running or held for transfer in Capybara Camp")
	}
	if moved := readMoveFence(file); moved != "" {
		if move != anyMove && moved != move {
			file.Close()
			return errSessionMoved
		}
		l.files[key] = file
		return nil
	}
	fence, err := readTransferFence(file)
	if err != nil || (fence != "" && fence != handoff) {
		file.Close()
		return errors.New("This local session is held for a cloud transfer and cannot start locally until the transfer is reconciled")
	}
	l.files[key] = file
	return nil
}

const transferFencePrefix = "capybara-transfer-v1:"

func readTransferFence(file *os.File) (string, error) {
	data, err := io.ReadAll(io.LimitReader(io.NewSectionReader(file, 0, 128), 128))
	if err != nil || len(data) == 0 {
		return "", err
	}
	if len(data) != len(transferFencePrefix)+37 || string(data[:len(transferFencePrefix)]) != transferFencePrefix || data[len(data)-1] != '\n' {
		return "", errors.New("Invalid transfer fence")
	}
	id := string(data[len(transferFencePrefix) : len(data)-1])
	parsed, err := uuid.Parse(id)
	if err != nil || parsed == uuid.Nil || parsed.String() != id {
		return "", errors.New("Invalid transfer fence")
	}
	return id, nil
}

// A move marker has the same shape as a transfer marker, with its own prefix.
const moveFencePrefix = "capybara-move-v1:"

func readMoveFence(file *os.File) string {
	data, err := io.ReadAll(io.LimitReader(io.NewSectionReader(file, 0, 128), 128))
	if err != nil || len(data) != len(moveFencePrefix)+37 || string(data[:len(moveFencePrefix)]) != moveFencePrefix || data[len(data)-1] != '\n' {
		return ""
	}
	id := string(data[len(moveFencePrefix) : len(data)-1])
	if parsed, err := uuid.Parse(id); err != nil || parsed == uuid.Nil || parsed.String() != id {
		return ""
	}
	return id
}

func (l *sessionLocks) fence(key, handoff string) error {
	id, err := uuid.Parse(handoff)
	if err != nil || id == uuid.Nil || id.String() != handoff {
		return errors.New("Invalid handoff identity")
	}
	file := l.files[key]
	if file == nil {
		return errors.New("Acquire the source before fencing it")
	}
	existing, err := readTransferFence(file)
	if err != nil || (existing != "" && existing != handoff) {
		return errors.New("Another transfer owns this source")
	}
	return l.writeFence(file, transferFencePrefix+handoff+"\n")
}

// fenceMove marks the source of a session move so Camp never runs that stale
// copy again. Only a later move back clears it.
func (l *sessionLocks) fenceMove(key, move string) error {
	if !installUUID(move) {
		return errors.New("Invalid move identity")
	}
	file := l.files[key]
	if file == nil {
		return errors.New("Acquire the source before fencing it")
	}
	if existing := readMoveFence(file); existing == move {
		return nil
	} else if existing == "" {
		if fence, err := readTransferFence(file); err != nil || fence != "" {
			return errors.New("A cloud transfer holds this session")
		}
	}
	return l.writeFence(file, moveFencePrefix+move+"\n")
}

// clearMoveFence makes a move destination current again. Transfer markers
// are never cleared here.
func (l *sessionLocks) clearMoveFence(key string) error {
	file := l.files[key]
	if file == nil || readMoveFence(file) == "" {
		return nil
	}
	if err := file.Truncate(0); err != nil {
		return err
	}
	return file.Sync()
}

func (l *sessionLocks) writeFence(file *os.File, marker string) error {
	data := []byte(marker)
	_, err := file.WriteAt(data, 0)
	if err != nil {
		return err
	}
	if err = file.Truncate(int64(len(data))); err != nil {
		return err
	}
	if err = file.Sync(); err != nil {
		return err
	}
	directory, err := os.Open(l.directory)
	if err != nil {
		return err
	}
	defer directory.Close()
	return directory.Sync()
}

func (l *sessionLocks) releaseFence(key, handoff string) error {
	if id, err := uuid.Parse(handoff); err != nil || id == uuid.Nil || id.String() != handoff {
		return errors.New("Invalid handoff identity")
	}
	if err := l.acquireForHandoff(key, handoff); err != nil {
		return err
	}
	return l.releaseHeldFence(key, handoff)
}

func (l *sessionLocks) releaseHeldFence(key, handoff string) error {
	file := l.files[key]
	existing, err := readTransferFence(file)
	if err != nil || (existing != "" && existing != handoff) {
		return errors.New("Another transfer owns this source")
	}
	if err := file.Truncate(0); err != nil {
		return err
	}
	return file.Sync()
}

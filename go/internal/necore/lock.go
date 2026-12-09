//go:build unix

// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"syscall"
)

type fileLock struct {
	file *os.File
}

func acquireOperationLock(runDirectory string) (*fileLock, error) {
	if runDirectory == "" {
		return nil, errors.New("run_directory is required for operation lock")
	}
	if err := os.MkdirAll(runDirectory, 0o700); err != nil {
		return nil, fmt.Errorf("prepare operation lock directory: %w", err)
	}
	path := filepath.Join(runDirectory, "operation.lock")
	f, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, fmt.Errorf("open operation lock: %w", err)
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX); err != nil {
		_ = f.Close()
		return nil, fmt.Errorf("acquire operation lock: %w", err)
	}
	return &fileLock{file: f}, nil
}

func (l *fileLock) Close() error {
	if l == nil || l.file == nil {
		return nil
	}
	_ = syscall.Flock(int(l.file.Fd()), syscall.LOCK_UN)
	return l.file.Close()
}

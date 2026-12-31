package main

import "os"

// cappedLog keeps the current file and one older one, each at most max bytes. log.Logger serialises the writes.
type cappedLog struct {
	*os.File
	path string
	size int64
	max  int64
}

func openLog(path string, max int64) (*cappedLog, error) {
	l := &cappedLog{path: path, max: max}
	return l, l.open()
}

func (l *cappedLog) open() error {
	f, err := os.OpenFile(l.path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o640)
	if err != nil {
		return err
	}
	info, err := f.Stat()
	if err != nil {
		f.Close()
		return err
	}
	if l.File != nil {
		l.File.Close()
	}
	l.File, l.size = f, info.Size()
	return nil
}

func (l *cappedLog) Write(p []byte) (int, error) {
	if l.size+int64(len(p)) > l.max {
		// A line that cannot be kept within the limit is lost.
		if err := os.Rename(l.path, l.path+".1"); err != nil && !os.IsNotExist(err) {
			return 0, err
		}
		if err := l.open(); err != nil {
			return 0, err
		}
	}
	n, err := l.File.Write(p)
	l.size += int64(n)
	return n, err
}

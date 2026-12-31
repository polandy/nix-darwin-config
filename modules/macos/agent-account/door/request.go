package main

import (
	"bytes"
	"encoding/json"
	"io"
	"os"
	"regexp"
	"syscall"
)

const (
	maxRequest = 5 << 20
	maxLine    = 32 << 10
)

var taskName = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,40}$`)

type request struct {
	Project string `json:"project"`
	Task    string `json:"task"`
	Commit  string `json:"commit"`
	Title   string `json:"title"`
	Body    string `json:"body"`
}

// readRequest reads the file once, so that a later change by its owner counts for nothing.
func readRequest(path string, owner uint) ([]byte, error) {
	// O_NONBLOCK: a FIFO must not hold up the door.
	file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, refuse("file", "it cannot be opened, or is a link")
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() {
		return nil, refuse("file", "it is not a regular file")
	}
	if stat, ok := info.Sys().(*syscall.Stat_t); !ok || uint(stat.Uid) != owner {
		return nil, refuse("file", "it has the wrong owner")
	}
	data, err := io.ReadAll(io.LimitReader(file, maxRequest+1))
	if err != nil {
		return nil, refuse("file", "it cannot be read")
	}
	if len(data) > maxRequest {
		return nil, refuse("file", "it has more than %d bytes", maxRequest)
	}
	return data, nil
}

// parseRequest splits the file into its first line and the bundle.
func parseRequest(data []byte) (req request, bundle []byte, err error) {
	line, bundle, found := bytes.Cut(data, []byte("\n"))
	if !found || len(line) > maxLine {
		return req, nil, refuse("file", "its first line has more than %d bytes or no end", maxLine)
	}
	decoder := json.NewDecoder(bytes.NewReader(line))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&req) != nil {
		return req, nil, refuse("file", "its first line is not the expected JSON")
	}
	if _, err := decoder.Token(); err != io.EOF {
		return req, nil, refuse("file", "its first line holds more than one JSON object")
	}
	return req, bundle, nil
}

func checkProject(list string, req request) error {
	data, err := os.ReadFile(list)
	projects := map[string]string{}
	if err != nil || json.Unmarshal(data, &projects) != nil {
		return refuse("project", "the list of projects cannot be read")
	}
	if projects[req.Project] == "" {
		return refuse("project", "it is not on the list")
	}
	if !taskName.MatchString(req.Task) {
		return refuse("task", "its name must match %s", taskName)
	}
	return nil
}

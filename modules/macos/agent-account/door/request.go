package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"syscall"
)

const (
	maxRequest = 5 << 20
	maxLine    = 32 << 10
	maxResult  = 8 * maxLine // The text can grow sixfold as JSON, and has the footer.
)

var taskName = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,40}$`)

type request struct {
	Project string `json:"project"`
	Task    string `json:"task"`
	Commit  string `json:"commit"`
	Title   string `json:"title"`
	Body    string `json:"body"`
}

// result is what the checks let through: the request with the door's footer, and the repository that holds its commits.
type result struct {
	request
	Quarantine string `json:"quarantine"`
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
	if !parseStrings(line, req.fields()) {
		return req, nil, refuse("file", "its first line is not one JSON object with exactly the expected fields, each once and a string")
	}
	return req, bundle, nil
}

// readResult takes the output of a check that passed, and nothing else.
func readResult(ctx context.Context, in io.Reader) (res result, err error) {
	var data []byte
	var readErr error // Not err: after the time limit the reader goes on.
	done := make(chan struct{})
	go func() {
		data, readErr = io.ReadAll(io.LimitReader(in, maxResult+1))
		close(done)
	}()
	select {
	case <-ctx.Done():
		return result{}, refuse("time", tooLong)
	case <-done:
	}
	line, passes := bytes.CutPrefix(data, []byte("passes\n"))
	fields := res.fields()
	fields["quarantine"] = &res.Quarantine
	if readErr != nil || len(data) > maxResult || !passes || !parseStrings(line, fields) || !filepath.IsAbs(res.Quarantine) {
		return result{}, refuse("result", "it is not that of a check that passed")
	}
	return res, nil
}

func (req *request) fields() map[string]*string {
	return map[string]*string{
		"project": &req.Project, "task": &req.Task, "commit": &req.Commit, "title": &req.Title, "body": &req.Body,
	}
}

// parseStrings is strict where encoding/json is not: it takes a key in another case, and the last of two.
func parseStrings(line []byte, fields map[string]*string) bool {
	decoder := json.NewDecoder(bytes.NewReader(line))
	if start, err := decoder.Token(); err != nil || start != json.Delim('{') {
		return false
	}
	for decoder.More() {
		key, _ := decoder.Token()
		name, _ := key.(string)
		value, err := decoder.Token()
		text, isString := value.(string)
		if fields[name] == nil || err != nil || !isString {
			return false
		}
		*fields[name] = text
		delete(fields, name)
	}
	if _, err := decoder.Token(); err != nil || len(fields) != 0 {
		return false
	}
	_, err := decoder.Token()
	return err == io.EOF
}

// checkProject returns the project's owner/name on GitHub.
func checkProject(list, project string) (string, error) {
	data, err := os.ReadFile(list)
	projects := map[string]string{}
	if err != nil || json.Unmarshal(data, &projects) != nil {
		return "", refuse("project", "the list of projects cannot be read")
	}
	if projects[project] == "" {
		return "", refuse("project", "it is not on the list")
	}
	return projects[project], nil
}

func checkTask(task string) error {
	if !taskName.MatchString(task) {
		return refuse("task", "its name must match %s", taskName)
	}
	return nil
}

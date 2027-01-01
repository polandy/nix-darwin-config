package main

import (
	"bytes"
	"cmp"
	"context"
	"encoding/base64"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	tooLong   = "it took too long or was stopped"
	maxOutput = 32 << 20
	maxCommit = 8 << 10
	maxList   = 2 << 20 // Room for maxFiles paths of maxPath with all their folders.
)

// repo is a bare repository that the door made.
type repo struct {
	ctx      context.Context
	git, dir string
	most     int // Bytes of output; 0 means maxOutput.
	env      []string
	shared   bool // Git stays in the door's own process group, for a caller that ends all of it.
}

func (r repo) upTo(most int) repo {
	r.most = most
	return r
}

// capped is no bytes.Buffer itself: its ReadFrom would go around the limit.
type capped struct {
	data bytes.Buffer
	most int
}

func (c *capped) Write(p []byte) (int, error) {
	if c.data.Len()+len(p) > c.most {
		return 0, errors.New("too much output")
	}
	return c.data.Write(p)
}

// run drops what git says about an error: it can repeat text of the request.
func (r repo) run(stdin []byte, args ...string) ([]byte, error) {
	cmd := exec.CommandContext(r.ctx, r.git, append([]string{
		"--git-dir=" + r.dir, "-c", "core.hooksPath=/dev/null", "-c", "protocol.allow=never",
	}, args...)...)
	cmd.Dir = "/"
	cmd.Env = append([]string{
		"GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null", "GIT_TERMINAL_PROMPT=0",
		"GIT_ATTR_NOSYSTEM=1", "GIT_NO_REPLACE_OBJECTS=1", "LC_ALL=C",
	}, r.env...)
	cmd.WaitDelay = 5 * time.Second
	if !r.shared {
		endTogether(cmd)
	}
	cmd.Stdin = bytes.NewReader(stdin)
	out := capped{most: cmp.Or(r.most, maxOutput)}
	cmd.Stdout = &out
	err := cmd.Run()
	return out.data.Bytes(), err
}

// endTogether gives the command a process group of its own, so that its helpers, which can have the token too, end with it.
func endTogether(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error { return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) }
	cmd.WaitDelay = 5 * time.Second
}

// online allows the one protocol of the URL. The token goes through the environment, because everyone can read arguments.
func (r repo) online(base, token string, args ...string) ([]byte, error) {
	scheme, _, _ := strings.Cut(base, "://")
	count := "3"
	if token == "" {
		count = "2"
	}
	r.env = []string{
		"GIT_CONFIG_COUNT=" + count, "GIT_CONFIG_KEY_0=protocol." + scheme + ".allow", "GIT_CONFIG_VALUE_0=always", "GIT_CONFIG_KEY_1=http.followRedirects", "GIT_CONFIG_VALUE_1=false",
		"GIT_CONFIG_KEY_2=http." + base + ".extraHeader", "GIT_CONFIG_VALUE_2=Authorization: Basic " + base64.StdEncoding.EncodeToString([]byte("x-access-token:"+token)),
	}
	return r.run(nil, args...)
}

// refuse names the time limit when that is what stopped git.
func (r repo) refuse(rule, format string, args ...any) error {
	if r.ctx.Err() != nil {
		return refuse("time", tooLong)
	}
	return refuse(rule, format, args...)
}

// create makes the repository, which reads the objects of another one, but not its configuration.
func (r repo) create(other string) error {
	if err := os.Mkdir(r.dir, 0o700); err != nil {
		return err
	}
	if _, err := r.run(nil, "init", "--quiet", "--bare", "--object-format=sha1", "--template="); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(r.dir, "objects", "info", "alternates"), []byte(filepath.Join(other, "objects")+"\n"), 0o600)
}

// unpack makes the repository, with the objects of main at hand. Not `git fetch`: from a bundle it skips fsck.
func (r repo) unpack(main repo, pack []byte) error {
	if r.create(main.dir) != nil {
		return r.refuse("pack", "the quarantine exists or cannot be made")
	}
	if _, err := r.run(pack, "index-pack", "--strict=badFilemode=error", "--stdin", "--fix-thin", "--max-input-size="+strconv.Itoa(maxRequest)); err != nil {
		return r.refuse("pack", "git index-pack --strict does not accept it")
	}
	return nil
}

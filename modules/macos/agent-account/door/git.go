package main

import (
	"bytes"
	"cmp"
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"time"
)

const (
	maxOutput = 32 << 20
	maxCommit = 8 << 10
	maxList   = 2 << 20 // Room for maxFiles paths of maxPath with all their folders.
)

// repo is a bare repository that the door made.
type repo struct {
	ctx      context.Context
	git, dir string
	most     int // Bytes of output; 0 means maxOutput.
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
	cmd.Env = []string{
		"GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null", "GIT_TERMINAL_PROMPT=0",
		"GIT_ATTR_NOSYSTEM=1", "GIT_NO_REPLACE_OBJECTS=1", "LC_ALL=C",
	}
	cmd.WaitDelay = 5 * time.Second
	cmd.Stdin = bytes.NewReader(stdin)
	out := capped{most: cmp.Or(r.most, maxOutput)}
	cmd.Stdout = &out
	err := cmd.Run()
	return out.data.Bytes(), err
}

// refuse names the time limit when that is what stopped git.
func (r repo) refuse(rule, format string, args ...any) error {
	if r.ctx.Err() != nil {
		return refuse("time", "the checks took too long")
	}
	return refuse(rule, format, args...)
}

// unpack makes the repository, with the objects of main at hand. Not `git fetch`: from a bundle it skips fsck.
func (r repo) unpack(main repo, pack []byte) error {
	if os.Mkdir(r.dir, 0o700) != nil {
		return refuse("pack", "the quarantine exists or cannot be made")
	}
	if _, err := r.run(nil, "init", "--quiet", "--bare", "--object-format=sha1", "--template="); err != nil {
		return r.refuse("pack", "the quarantine cannot be made")
	}
	alternates := filepath.Join(r.dir, "objects", "info", "alternates")
	if os.WriteFile(alternates, []byte(filepath.Join(main.dir, "objects")+"\n"), 0o600) != nil {
		return refuse("pack", "the quarantine cannot be made")
	}
	if _, err := r.run(pack, "index-pack", "--strict=badFilemode=error", "--stdin", "--fix-thin", "--max-input-size="+strconv.Itoa(maxRequest)); err != nil {
		return r.refuse("pack", "git index-pack --strict does not accept it")
	}
	return nil
}

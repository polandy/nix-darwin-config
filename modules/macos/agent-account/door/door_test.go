package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
)

const (
	who = "agent <agent@localhost> 1700000000 +0000"
	// Rules 1 to 5 passed: the answer until the rest is built.
	good = "refused: paths: this version of the door cannot check them yet"
)

// fixture holds a request that passes; each test breaks one thing. main and the agent's objects are in separate repositories.
type fixture struct {
	*testing.T
	git, dir, clone, agent string
	base, tree, tip        string
	version                string
	req                    map[string]any
	bundle, file           []byte
	flags                  []string
}

func newFixture(t *testing.T) *fixture {
	git, err := exec.LookPath("git")
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	f := &fixture{T: t, git: git, dir: dir, clone: dir + "/clones/demo.git", agent: dir + "/agent.git", version: "2"}
	if err := os.Mkdir(dir+"/clones", 0o755); err != nil {
		t.Fatal(err)
	}
	f.run(f.clone, "", "init", "-q", "--bare")
	mainTree := f.treeWith(f.clone, "README.md", "main\n")
	f.base = f.object(f.clone, "commit", "tree "+mainTree+"\nauthor o <o@example.org> 1600000000 +0000\ncommitter o <o@example.org> 1600000000 +0000\n\nfirst\n")
	f.run(f.clone, "", "update-ref", "refs/heads/main", f.base)
	f.run(dir, "", "clone", "-q", "--bare", f.clone, f.agent)
	f.tree = f.treeWith(f.agent, "README.md", "changed\n")
	f.write("projects.json", `{"demo": "owner/demo"}`)
	f.req = map[string]any{"project": "demo", "task": "kind-panda", "title": "fix(demo): correct the text", "body": "What changed."}
	f.offer(f.commit("fix: correct the text", f.base))
	return f
}

func (f *fixture) run(repo, stdin string, args ...string) string {
	f.Helper()
	cmd := exec.Command(f.git, args...)
	cmd.Env = []string{"GIT_DIR=" + repo, "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null", "GIT_CONFIG_COUNT=1", "GIT_CONFIG_KEY_0=init.defaultBranch", "GIT_CONFIG_VALUE_0=main"}
	if args[0] == "clone" {
		cmd.Env = cmd.Env[1:]
	}
	cmd.Stdin = strings.NewReader(stdin)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		f.Fatalf("git %v: %v: %s", args, err, &stderr)
	}
	return strings.TrimSpace(string(out))
}

func (f *fixture) object(repo, kind, text string) string {
	f.Helper()
	return f.run(repo, text, "hash-object", "-w", "--stdin", "-t", kind)
}

func (f *fixture) treeWith(repo, name, content string) string {
	f.Helper()
	return f.run(repo, "100644 blob "+f.object(repo, "blob", content)+"\t"+name+"\n", "mktree")
}

func (f *fixture) commit(message string, parents ...string) string {
	f.Helper()
	text := "tree " + f.tree + "\n"
	for _, parent := range parents {
		text += "parent " + parent + "\n"
	}
	return f.object(f.agent, "commit", text+"author "+who+"\ncommitter "+who+"\n\n"+message+"\n")
}

// offer makes tip the commit of the request and bundles it as the judge does.
func (f *fixture) offer(tip string, revs ...string) {
	f.Helper()
	f.tip, f.req["commit"] = tip, tip
	f.run(f.agent, "", "update-ref", "refs/judge/kind-panda", tip)
	path := f.dir + "/bundle"
	if len(revs) == 0 {
		revs = []string{f.base + "..refs/judge/kind-panda"}
	}
	args := append([]string{"bundle", "create", "-q", "--version=" + f.version, path}, revs...)
	f.run(f.agent, "", args...)
	data, err := os.ReadFile(path)
	if err != nil {
		f.Fatal(err)
	}
	f.bundle = data
}

func (f *fixture) write(name string, data string) {
	f.Helper()
	if err := os.WriteFile(filepath.Join(f.dir, name), []byte(data), 0o644); err != nil {
		f.Fatal(err)
	}
}

// door runs the program on the request and returns its line, with TIP for the commit.
func (f *fixture) door() string {
	f.Helper()
	path := f.dir + "/request"
	if _, err := os.Lstat(path); err != nil {
		if f.file == nil {
			line, err := json.Marshal(f.req)
			if err != nil {
				f.Fatal(err)
			}
			f.file = append(append(line, '\n'), f.bundle...)
		}
		f.write("request", string(f.file))
	}
	args := append([]string{
		"-owner", fmt.Sprint(os.Getuid()), "-projects", f.dir + "/projects.json", "-clones", f.dir + "/clones",
		"-quarantine", f.dir + "/quarantine", "-git", f.git,
	}, f.flags...)
	var out bytes.Buffer
	if code := run(append(args, path), &out); code != 1 {
		f.Errorf("exit code %d", code)
	}
	return strings.ReplaceAll(strings.TrimSuffix(out.String(), "\n"), f.tip, "TIP")
}

func (f *fixture) replace(old, new string) {
	f.Helper()
	if !bytes.Contains(f.bundle, []byte(old)) {
		f.Fatalf("the bundle does not contain %q", old)
	}
	f.bundle = bytes.Replace(f.bundle, []byte(old), []byte(new), 1)
}

func (f *fixture) chain(n int) string {
	f.Helper()
	tip := f.base
	for range n {
		tip = f.commit("fix: correct the text", tip)
	}
	return tip
}

func TestRules(t *testing.T) {
	const (
		notV2   = "refused: bundle: it is not a bundle of version 2"
		message = `refused: commits: TIP has a message that is not one line like "fix(scope): what it does"`
		badLine = "refused: file: its first line is not the expected JSON"
	)
	for _, test := range []struct {
		name, want string
		change     func(f *fixture)
	}{
		{"good", good, func(f *fixture) {}},
		{"30 commits", good, func(f *fixture) { f.offer(f.chain(30)) }},

		{"link", "refused: file: it cannot be opened, or is a link", func(f *fixture) {
			f.write("elsewhere", "")
			if err := os.Symlink(f.dir+"/elsewhere", f.dir+"/request"); err != nil {
				f.Fatal(err)
			}
		}},
		{"fifo", "refused: file: it is not a regular file", func(f *fixture) {
			if err := syscall.Mkfifo(f.dir+"/request", 0o644); err != nil {
				f.Fatal(err)
			}
		}},
		{"owner", "refused: file: it has the wrong owner", func(f *fixture) { f.flags = []string{"-owner", fmt.Sprint(os.Getuid() + 1)} }},
		{"size", "refused: file: it has more than 5242880 bytes", func(f *fixture) { f.bundle = append(f.bundle, make([]byte, maxRequest)...) }},
		{"long line", "refused: file: its first line has more than 32768 bytes or no end", func(f *fixture) { f.req["body"] = strings.Repeat("a", maxLine) }},
		{"no line", "refused: file: its first line has more than 32768 bytes or no end", func(f *fixture) { f.file = []byte("{}") }},
		{"unknown field", badLine, func(f *fixture) { f.req["branch"] = "main" }},
		{"wrong type", badLine, func(f *fixture) { f.req["task"] = 1 }},
		{"second object", "refused: file: its first line holds more than one JSON object", func(f *fixture) { f.file = []byte("{} {}\n") }},

		{"project", "refused: project: it is not on the list", func(f *fixture) { f.req["project"] = "../demo" }},
		{"no project list", "refused: project: the list of projects cannot be read", func(f *fixture) { f.flags = []string{"-projects", f.dir + "/none"} }},
		{"broken project list", "refused: project: the list of projects cannot be read", func(f *fixture) { f.write("projects.json", "{") }},
		{"task", "refused: task: its name must match ^[a-z0-9][a-z0-9-]{0,40}$", func(f *fixture) { f.req["task"] = "kind/panda" }},

		{"version 3", notV2, func(f *fixture) { f.version = "3"; f.offer(f.tip) }},
		{"no bundle", notV2, func(f *fixture) { f.bundle = nil }},
		{"capability", "refused: bundle: its header has a line that is neither a prerequisite nor a ref", func(f *fixture) { f.replace("bundle\n", "bundle\n@filter=blob:none\n") }},
		{"two refs", "refused: bundle: it has 2 refs, not one", func(f *fixture) {
			f.run(f.agent, "", "update-ref", "refs/heads/other", f.tip)
			f.offer(f.tip, f.base+"..refs/judge/kind-panda", "refs/heads/other")
		}},
		{"other ref", "refused: bundle: its ref is not refs/judge/<task> at the commit of the request", func(f *fixture) { f.replace("refs/judge/kind-panda", "refs/heads/main") }},
		{"other commit", "refused: bundle: its ref is not refs/judge/<task> at the commit of the request", func(f *fixture) { f.req["commit"] = f.base }},
		{"commit with more text", "refused: bundle: the commit of the request is not a hash", func(f *fixture) {
			f.replace(f.tip+" refs", f.tip+" \x1b[31m\u202e refs")
			f.req["commit"] = f.tip + " \x1b[31m\u202e"
		}},
		{"whole history", "refused: bundle: it has 0 prerequisites, not one", func(f *fixture) { f.offer(f.tip, "refs/judge/kind-panda") }},
		{"base not on main", "refused: bundle: its prerequisite is not a commit of main", func(f *fixture) {
			first := f.tip
			f.offer(f.commit("fix: more", first), first+"..refs/judge/kind-panda")
		}},
		{"no clone of main", "refused: bundle: its prerequisite is not a commit of main", func(f *fixture) {
			if err := os.RemoveAll(f.clone); err != nil {
				f.Fatal(err)
			}
		}},

		{"tree with .GIT", "refused: pack: git index-pack --strict does not accept it", func(f *fixture) {
			f.tree = f.treeWith(f.agent, ".GIT", "x\n")
			f.offer(f.commit("fix: correct the text", f.base))
		}},
		{"cut pack", "refused: pack: git index-pack --strict does not accept it", func(f *fixture) { f.bundle = f.bundle[:len(f.bundle)-1] }},
		{"used quarantine", "refused: pack: the quarantine exists or cannot be made", func(f *fixture) {
			if err := os.Mkdir(f.dir+"/quarantine", 0o700); err != nil {
				f.Fatal(err)
			}
		}},
		{"time", "refused: time: the checks took too long", func(f *fixture) { f.flags = []string{"-timeout", "1ns"} }},

		{"31 commits", "refused: commits: there are more than 30, or they do not start at the bundle's prerequisite", func(f *fixture) { f.offer(f.chain(31)) }},
		{"no commits", "refused: commits: there are none", func(f *fixture) {
			f.replace(f.tip+" refs", f.base+" refs")
			f.req["commit"] = f.base
		}},
		{"tag", "refused: commits: TIP is not a commit", func(f *fixture) {
			f.offer(f.object(f.agent, "tag", "object "+f.tip+"\ntype commit\ntag x\ntagger "+who+"\n\nx\n"))
		}},
		{"merge", "refused: commits: TIP has 2 parents, not one", func(f *fixture) {
			f.offer(f.commit("fix: merge", f.tip, f.commit("fix: other", f.base)))
		}},
		{"extra header", "refused: commits: TIP has other headers than tree, parent, author and committer", func(f *fixture) {
			f.offer(f.object(f.agent, "commit", "tree "+f.tree+"\nparent "+f.base+"\nauthor "+who+"\ncommitter "+who+"\nnote hidden\n\nfix: correct the text\n"))
		}},
		{"author", "refused: commits: TIP is not by agent <agent@localhost>", func(f *fixture) {
			f.offer(f.object(f.agent, "commit", "tree "+f.tree+"\nparent "+f.base+"\nauthor o <o@example.org> 1 +0000\ncommitter "+who+"\n\nfix: correct the text\n"))
		}},
		{"committer", "refused: commits: TIP is not by agent <agent@localhost>", func(f *fixture) {
			f.offer(f.object(f.agent, "commit", "tree "+f.tree+"\nparent "+f.base+"\nauthor "+who+"\ncommitter o <o@example.org> 1 +0000\n\nfix: correct the text\n"))
		}},
		{"message with a trailer", message, func(f *fixture) { f.offer(f.commit("fix: correct the text\n\nCloses: 1", f.base)) }},
		{"message with skip ci", message, func(f *fixture) { f.offer(f.commit("fix: text [skip ci]", f.base)) }},
		{"message of another type", message, func(f *fixture) { f.offer(f.commit("ci: change the text", f.base)) }},
		{"title", `refused: title: it must be one line like "fix(scope): what it does", in plain letters, without a sign such as # or @`, func(f *fixture) { f.req["title"] = "fix: closes #1" }},
	} {
		t.Run(test.name, func(t *testing.T) {
			f := newFixture(t)
			test.change(f)
			if got := f.door(); got != test.want {
				t.Errorf("got  %s\nwant %s", got, test.want)
			}
		})
	}
}

// Each commit becomes public, not only the last one.
func TestMiddleCommit(t *testing.T) {
	f := newFixture(t)
	middle := f.commit("Fix: wrong", f.tip)
	f.offer(f.commit("fix: right", middle))
	want := "refused: commits: " + middle + ` has a message that is not one line like "fix(scope): what it does"`
	if got := f.door(); got != want {
		t.Errorf("got  %s\nwant %s", got, want)
	}
}

func TestEnvironmentDoesNotReachGit(t *testing.T) {
	f := newFixture(t)
	t.Setenv("GIT_OBJECT_DIRECTORY", "/nonexistent")
	if got := f.door(); got != good {
		t.Error(got)
	}
}

func TestGitOutputIsLimited(t *testing.T) {
	f := newFixture(t)
	blob := f.object(f.clone, "blob", strings.Repeat("a", maxOutput+1))
	if _, err := (repo{t.Context(), f.git, f.clone}).run(nil, "cat-file", "blob", blob); err == nil {
		t.Error("more output than allowed was accepted")
	}
}

func TestArguments(t *testing.T) {
	for _, args := range [][]string{{}, {"-git", "git", "-clones", "/c", "-quarantine", "/q", "request"}, {"-unknown", "request"}} {
		var out bytes.Buffer
		if code := run(args, &out); code != 2 || out.Len() != 0 {
			t.Errorf("%q: exit code %d, output %q", args, code, &out)
		}
	}
}

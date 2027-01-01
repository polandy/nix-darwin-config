package main

import (
	"bytes"
	"encoding/hex"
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
	who  = "agent <agent@localhost> 1700000000 +0000"
	good = "passes\n" + `{"project":"demo","task":"kind-panda","commit":"TIP","title":"fix(demo): correct the text","body":"What changed.\n\n---\nCommits: 1, files: 1, changed lines: 2.\n\nExisting tests changed: none\n","quarantine":"DIR/quarantine"}`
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
	mainTree := f.treeOf(f.clone, "", mainEntries...)
	f.base = f.object(f.clone, "commit", "tree "+mainTree+"\nauthor o <o@example.org> 1600000000 +0000\ncommitter o <o@example.org> 1600000000 +0000\n\nfirst\n")
	f.run(f.clone, "", "update-ref", "refs/heads/main", f.base)
	f.run(dir, "", "clone", "-q", "--bare", f.clone, f.agent)
	f.tree = f.treeOf(f.agent, f.base, entry{"100644", "README.md", "changed\n"})
	f.write("words", "# own names\nHome.Example # a comment\n192.0.2.7/32\n")
	f.write("more-words", "Gr\u00fcnwald\n")
	f.write("projects.json", `{"demo": "owner/demo"}`)
	f.req = map[string]any{"project": "demo", "task": "kind-panda", "title": "fix(demo): correct the text", "body": "What changed."}
	f.offer(f.commit("fix: correct the text", f.base))
	return f
}

func (f *fixture) run(repo, stdin string, args ...string) string {
	f.Helper()
	cmd := exec.Command(f.git, args...)
	cmd.Env = []string{"GIT_DIR=" + repo, "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null", "GIT_CONFIG_COUNT=2", "GIT_CONFIG_KEY_0=init.defaultBranch", "GIT_CONFIG_VALUE_0=main", "GIT_CONFIG_KEY_1=core.ignorecase", "GIT_CONFIG_VALUE_1=false", "GIT_INDEX_FILE=" + f.dir + "/index"}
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

type entry struct{ mode, path, content string }

var mainEntries = []entry{
	{"100644", "README.md", "main\n"},
	{"100644", ".github/agent-protected", "# comment\nguard/\n*.config.*\nexisting:e2e/\n!e2e/*.spec.ts\n"},
	{"100755", "bin/tool", "tool\n"},
	{"100644", "e2e/helper.ts", "helper\n"},
	{"100644", "e2e/login.spec.ts", "login\n"},
	{"100644", "src/a.test.ts", "test\n"},
	{"100644", "src/a.ts", "a\n"},
	{"100644", "src/Twice", "1\n"},
	{"100644", "src/twice", "2\n"},
}

// treeOf changes the tree of a commit; an entry with mode 0 is deleted, content of a submodule is its commit.
func (f *fixture) treeOf(repo, from string, entries ...entry) string {
	f.Helper()
	if from == "" {
		f.run(repo, "", "read-tree", "--empty")
	} else {
		f.run(repo, "", "read-tree", from)
	}
	info := ""
	for _, e := range entries {
		hash := noObject
		if e.mode == "160000" {
			hash = e.content
		} else if e.mode != "0" {
			hash = f.object(repo, "blob", e.content)
		}
		info += e.mode + " " + hash + "\t" + e.path + "\x00"
	}
	f.run(repo, info, "update-index", "-z", "--index-info")
	return f.run(repo, "", "write-tree")
}

// change offers one commit with these entries.
func (f *fixture) change(entries ...entry) {
	f.Helper()
	f.tree = f.treeOf(f.agent, f.base, entries...)
	f.offer(f.commit("fix: correct the text", f.base))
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
	// No fork while the file is open, or a parallel test's child holds it and a script is "text file busy".
	syscall.ForkLock.RLock()
	defer syscall.ForkLock.RUnlock()
	if err := os.WriteFile(filepath.Join(f.dir, name), []byte(data), 0o644); err != nil {
		f.Fatal(err)
	}
}

// door runs the program on the request and returns its line, with TIP for the commit and DIR for the folder.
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
		"check", "-owner", fmt.Sprint(os.Getuid()), "-projects", f.dir + "/projects.json", "-clones", f.dir + "/clones",
		"-quarantine", f.dir + "/quarantine", "-git", f.git, "-off", f.dir + "/door-off",
		"-words", f.dir + "/words", "-words", f.dir + "/more-words",
	}, f.flags...)
	var out bytes.Buffer
	if code := run(append(args, path), nil, &out, https); (code == 0) != strings.HasPrefix(out.String(), "passes\n") || code > 1 {
		f.Errorf("exit code %d", code)
	}
	return strings.NewReplacer(f.tip, "TIP", f.dir, "DIR").Replace(strings.TrimSuffix(out.String(), "\n"))
}

// firstLine changes the JSON text of the request.
func (f *fixture) firstLine(old, new string) {
	f.Helper()
	line, err := json.Marshal(f.req)
	if err != nil || !bytes.Contains(line, []byte(old)) {
		f.Fatalf("%s: no %s", line, old)
	}
	f.file = append(append(bytes.Replace(line, []byte(old), []byte(new), 1), '\n'), f.bundle...)
}

func (f *fixture) replace(old, new string) {
	f.Helper()
	if !bytes.Contains(f.bundle, []byte(old)) {
		f.Fatalf("the bundle does not contain %q", old)
	}
	f.bundle = bytes.Replace(f.bundle, []byte(old), []byte(new), 1)
}

// mainWith adds a commit to main and leaves the request as it is.
func (f *fixture) mainWith(e entry) {
	f.Helper()
	tree := f.treeOf(f.clone, f.base, e)
	tip := f.object(f.clone, "commit", "tree "+tree+"\nparent "+f.base+"\nauthor "+who+"\ncommitter "+who+"\n\nx\n")
	f.run(f.clone, "", "update-ref", "refs/heads/main", tip)
}

// oddMode offers a tree that git's own commands would not write.
func (f *fixture) oddMode(mode string) {
	f.Helper()
	blob, err := hex.DecodeString(f.object(f.agent, "blob", "x\n"))
	if err != nil {
		f.Fatal(err)
	}
	f.tree = f.run(f.agent, mode+" x\x00"+string(blob), "hash-object", "-w", "--stdin", "-t", "tree", "--literally")
	f.offer(f.commit("fix: correct the text", f.base))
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
		notV2     = "refused: bundle: it is not a bundle of version 2"
		message   = `refused: commits: TIP has a message that is not one line like "fix(scope): what it does", in plain letters, without a sign such as # or @`
		staleBase = "refused: base: protected files of main have changed since the branch started; it must start at a newer main"
		oddMode   = "refused: pack: git index-pack --strict does not accept it"
		badLine   = "refused: file: its first line is not one JSON object with exactly the expected fields, each once and a string"
	)
	for _, test := range []struct {
		name, want string
		change     func(f *fixture)
	}{
		{"good", good, func(f *fixture) {}},
		{"30 commits", strings.Replace(good, "Commits: 1", "Commits: 30", 1), func(f *fixture) { f.offer(f.chain(30)) }},

		{"off", "refused: off: the door is switched off", func(f *fixture) { f.write("door-off", "") }},
		{"off, before the request is read", "refused: off: the door is switched off", func(f *fixture) { f.write("door-off", ""); f.file = []byte("{}") }},
		{"off file is a link to nothing", "refused: off: the door is switched off", func(f *fixture) {
			if err := os.Symlink("/none", f.dir+"/door-off"); err != nil {
				f.Fatal(err)
			}
		}},
		{"off file in no folder", "refused: off: it cannot be seen whether the door is switched off", func(f *fixture) { f.flags = []string{"-off", f.dir + "/none/door-off"} }},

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
		{"missing field", badLine, func(f *fixture) { delete(f.req, "body") }},
		{"field in capitals", badLine, func(f *fixture) { f.firstLine(`"title"`, `"Title"`) }},
		{"field twice", badLine, func(f *fixture) { f.firstLine(`"title"`, `"task":"kind-panda","title"`) }},
		{"second object", badLine, func(f *fixture) { f.firstLine("}", "} {}") }},
		{"no object", badLine, func(f *fixture) { f.firstLine("{", "[{") }},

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
		{"no clone of main", "refused: project: the door's clone has no main", func(f *fixture) {
			if err := os.RemoveAll(f.clone); err != nil {
				f.Fatal(err)
			}
		}},

		{"tree with .GIT", "refused: pack: git index-pack --strict does not accept it", func(f *fixture) {
			f.tree = f.treeWith(f.agent, ".GIT", "x\n")
			f.offer(f.commit("fix: correct the text", f.base))
		}},
		{"mode 100664", oddMode, func(f *fixture) { f.oddMode("100664") }},
		{"mode 100600", oddMode, func(f *fixture) { f.oddMode("100600") }},
		{"mode 100000", oddMode, func(f *fixture) { f.oddMode("100000") }},
		{"cut pack", "refused: pack: git index-pack --strict does not accept it", func(f *fixture) { f.bundle = f.bundle[:len(f.bundle)-1] }},
		{"used quarantine", "refused: pack: the quarantine exists or cannot be made", func(f *fixture) {
			if err := os.Mkdir(f.dir+"/quarantine", 0o700); err != nil {
				f.Fatal(err)
			}
		}},
		{"time", "refused: time: it took too long or was stopped", func(f *fixture) { f.flags = []string{"-timeout", "1ns"} }},

		{"31 commits", "refused: commits: there are more than 30, or they do not start at the bundle's prerequisite", func(f *fixture) { f.offer(f.chain(31)) }},
		{"no commits", "refused: commits: there are none", func(f *fixture) {
			f.replace(f.tip+" refs", f.base+" refs")
			f.req["commit"] = f.base
		}},
		{"large commit", "refused: commits: TIP cannot be read, or is too large", func(f *fixture) { f.offer(f.commit(strings.Repeat("a", maxCommit), f.base)) }},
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
		{"title", `refused: title: it is not one line like "fix(scope): what it does", in plain letters, without a sign such as # or @`, func(f *fixture) { f.req["title"] = "fix: closes #1" }},
		{"title with GH-1", "refused: title: it contains GH- before a digit", func(f *fixture) { f.req["title"] = "fix: closes gh-1" }},
		{"title with a long scope", `refused: title: it is not one line like "fix(scope): what it does", in plain letters, without a sign such as # or @`, func(f *fixture) { f.req["title"] = "fix(" + strings.Repeat("a", 41) + "): x" }},
		{"title with www", "refused: title: it contains www.", func(f *fixture) { f.req["title"] = "fix: see Www.example.org" }},
		{"message with GH-1", "refused: commits: TIP has a message that contains GH- before a digit", func(f *fixture) { f.offer(f.commit("fix: closes GH-1", f.base)) }},
		{"message with www", "refused: commits: TIP has a message that contains www.", func(f *fixture) { f.offer(f.commit("fix: see www.example.org", f.base)) }},

		{"link in the tree", `refused: paths: "x" in TIP is a link, a submodule or no plain file`, func(f *fixture) { f.change(entry{"120000", "x", "README.md"}) }},
		{"submodule", `refused: paths: "x" in TIP is a link, a submodule or no plain file`, func(f *fixture) { f.change(entry{"160000", "x", f.base}) }},
		{"new executable", `refused: paths: "x" in TIP is executable, but not on main`, func(f *fixture) { f.change(entry{"100755", "x", "x\n"}) }},
		{"made executable", `refused: paths: "src/a.ts" in TIP is executable, but not on main`, func(f *fixture) { f.change(entry{"100755", "src/a.ts", "a\n"}) }},
		{"executable of main", good, func(f *fixture) { f.change(entry{"100755", "bin/tool", "changed\n"}) }},
		{"empty tree", `refused: paths: "secret name" in TIP is an empty folder`, func(f *fixture) {
			empty := f.run(f.agent, "", "mktree")
			f.tree = f.run(f.agent, f.run(f.agent, "", "ls-tree", f.base)+"\n040000 tree "+empty+"\tsecret name\n", "mktree")
			f.offer(f.commit("fix: correct the text", f.base))
		}},
		{"path not ASCII", `refused: paths: "\u00fc\u202e" in TIP is too long or has a character other than plain ASCII, or one of \ : ` + "`", func(f *fixture) { f.change(entry{"100644", "\u00fc\u202e", "x\n"}) }},
		{"path with a colon", `refused: paths: "a:b" in TIP is too long or has a character other than plain ASCII, or one of \ : ` + "`", func(f *fixture) { f.change(entry{"100644", "a:b", "x\n"}) }},
		{"other case than main", `refused: paths: "readme.md" in TIP differs only in case from another path`, func(f *fixture) { f.change(entry{"100644", "readme.md", "x\n"}) }},
		{"folder in other case", `refused: paths: "SRC" in TIP differs only in case from another path`, func(f *fixture) { f.change(entry{"100644", "SRC/new.ts", "x\n"}) }},
		{"two new in other case", `refused: paths: "new" in TIP differs only in case from another path`, func(f *fixture) {
			f.change(entry{"100644", "NEW", "x\n"}, entry{"100644", "new", "x\n"})
		}},
		{"twice on main", `refused: paths: "src/twice" in TIP differs only in case from another path`, func(f *fixture) { f.change(entry{"100644", "src/twice", "x\n"}) }},
		{"protected built in", `refused: paths: "src/.npmrc" in TIP is protected`, func(f *fixture) { f.change(entry{"100644", "src/.npmrc", "x\n"}) }},
		{"protected by the project", `refused: paths: "Guard/x.ts" in TIP is protected`, func(f *fixture) { f.change(entry{"100644", "Guard/x.ts", "x\n"}) }},
		{"protected deleted", `refused: paths: "e2e/helper.ts" in TIP is protected`, func(f *fixture) { f.change(entry{"0", "e2e/helper.ts", ""}) }},
		{"new helper", good, func(f *fixture) { f.change(entry{"100644", "e2e/other.ts", "1\n2\n"}) }},
		{"changed tests", strings.Replace(good, "files: 1, changed lines: 2.\\n\\nExisting tests changed: none", "files: 2, changed lines: 3.\\n\\nExisting tests changed:\\n- `e2e/login.spec.ts`\\n- `src/a.test.ts`", 1), func(f *fixture) {
			f.change(entry{"100644", "e2e/login.spec.ts", "changed\n"}, entry{"0", "src/a.test.ts", ""})
		}},
		{"no protected list", "refused: paths: main has no .github/agent-protected", func(f *fixture) { f.mainWith(entry{"0", ".github/agent-protected", ""}) }},
		{"empty protected list", "refused: paths: .github/agent-protected on main is empty or has a line that is not understood", func(f *fixture) {
			f.mainWith(entry{"100644", ".github/agent-protected", "# nothing\n"})
		}},

		{"base before a protected file changed", staleBase, func(f *fixture) { f.mainWith(entry{"100644", ".github/workflows/ci.yml", "new\n"}) }},
		{"base before a file of the project's list changed", staleBase, func(f *fixture) { f.mainWith(entry{"0", "e2e/helper.ts", ""}) }},
		{"base before another file changed", good, func(f *fixture) { f.mainWith(entry{"100644", "src/a.ts", "new\n"}) }},

		{"very many files", "refused: size: the changes of TIP cannot be listed, or are too many", func(f *fixture) {
			blob, list := f.object(f.agent, "blob", "x\n"), ""
			for i := range maxList / 80 {
				list += fmt.Sprintf("100644 blob %s\t%d\n", blob, i)
			}
			f.tree = f.run(f.agent, list, "mktree")
			f.offer(f.commit("fix: correct the text", f.base))
		}},
		{"61 files", "refused: size: 61 files are changed, more than 60", func(f *fixture) {
			var entries []entry
			for i := range 61 {
				entries = append(entries, entry{"100644", fmt.Sprintf("new/%d", i), "x\n"})
			}
			f.change(entries...)
		}},
		{"3001 lines over two commits", "refused: size: more than 3000 lines are changed over all commits", func(f *fixture) {
			f.change(entry{"100644", "new", strings.Repeat("x\n", 1500)})
			f.tree = f.treeOf(f.agent, f.tip, entry{"100644", "new", ""}, entry{"100644", "newer", "x"})
			f.offer(f.commit("fix: more", f.tip))
		}},
		{"many short lines", "refused: size: more than 3000 lines are changed over all commits", func(f *fixture) { f.change(entry{"100644", "new", strings.Repeat("\n", maxBlob)}) }},
		{"large file", `refused: size: "new" in TIP has more than 524288 bytes`, func(f *fixture) { f.change(entry{"100644", "new", strings.Repeat("x", maxBlob+1)}) }},
		{"NUL", `refused: size: "new" in TIP is not UTF-8 text`, func(f *fixture) { f.change(entry{"100644", "new", strings.Repeat("x\n", 9000/6) + "\x00\n"}) }},
		{"not UTF-8", `refused: size: "new" in TIP is not UTF-8 text`, func(f *fixture) { f.change(entry{"100644", "new", "\xfc\n"}) }},

		{"word in a line", `refused: words: an added line of "src/b.ts" in TIP contains a private word`, func(f *fixture) {
			f.change(entry{"100644", "README.md", "x\n"}, entry{"100755", "bin/tool", "x\n"}, entry{"100644", "src/b.ts", "--- a\n@@ -1 +1 @@\nat HOME.example."})
		}},
		{"address in a line", `refused: words: an added line of "new" in TIP contains a private word`, func(f *fixture) { f.change(entry{"100644", "new", "192.0.2.7"}) }},
		{"word with an accent", `refused: words: an added line of "new" in TIP contains a private word`, func(f *fixture) { f.change(entry{"100644", "new", "GRU\u0308NWALD"}) }},
		{"word with an invisible character", `refused: words: an added line of "new" in TIP contains a private word`, func(f *fixture) { f.change(entry{"100644", "new", "home\u200b.exa\u00admple"}) }},
		{"word in a path", "refused: words: a path in TIP contains a private word", func(f *fixture) { f.change(entry{"100644", "home.example/x", "x\n"}) }},
		{"word in a protected path", "refused: words: a path in TIP contains a private word", func(f *fixture) { f.change(entry{"100644", ".home.example", "x\n"}) }},
		{"word in the title", "refused: words: the title contains a private word", func(f *fixture) { f.req["title"] = "fix: at Home.Example" }},
		{"word in the body", "refused: words: the body contains a private word", func(f *fixture) { f.req["body"] = "\uff28ome.example" }},
		{"word split by Markdown", "refused: words: the body contains a private word", func(f *fixture) { f.req["body"] = "home.**example**" }},
		{"word with an underscore split", "refused: words: the body contains a private word", func(f *fixture) {
			f.write("words", "home_lab")
			f.req["body"] = "home\uff3f**lab**"
		}},
		{"word in a quote", "refused: words: the body contains a private word", func(f *fixture) {
			f.write("words", "Jane Doe")
			f.req["body"] = "> Jane\n> Doe"
		}},
		{"word with an underscore", "refused: words: the body contains a private word", func(f *fixture) {
			f.write("words", "home_lab")
			f.req["body"] = "home_lab"
		}},
		{"word in the task", "refused: words: the task contains a private word", func(f *fixture) { f.write("words", "kind-panda") }},
		{"word in a message", "refused: words: the message of TIP contains a private word", func(f *fixture) { f.offer(f.commit("fix: home.example", f.base)) }},
		{"no words", "refused: words: a list of private words is empty", func(f *fixture) { f.write("words", "# none\n") }},
		{"words with a byte order mark", "refused: words: a list of private words is not plain UTF-8", func(f *fixture) { f.write("words", "\ufeffhome.example\n") }},
		{"words in UTF-16", "refused: words: a list of private words is not plain UTF-8", func(f *fixture) { f.write("words", "h\x00o\x00m\x00e\x00") }},
		{"words in Latin-1", "refused: words: a list of private words is not plain UTF-8", func(f *fixture) { f.write("words", "Gr\xfcnwald\n") }},
		{"no list of words", "refused: words: a list of private words cannot be read", func(f *fixture) { f.flags = []string{"-words", f.dir + "/none"} }},

		{"body", "refused: text: the PR text contains @", func(f *fixture) { f.req["body"] = "Thanks \uff20someone" }},
	} {
		t.Run(test.name, func(t *testing.T) {
			t.Parallel()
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
	want := "refused: commits: " + middle + ` has a message that is not one line like "fix(scope): what it does", in plain letters, without a sign such as # or @`
	if got := f.door(); got != want {
		t.Errorf("got  %s\nwant %s", got, want)
	}
}

// A protected file that a later commit puts back is still public.
func TestMiddlePath(t *testing.T) {
	f := newFixture(t)
	f.change(entry{"100644", "package.json", "{}\n"})
	middle := f.tip
	f.tree = f.treeOf(f.agent, middle, entry{"0", "package.json", ""}, entry{"100644", "new", "x\n"})
	f.offer(f.commit("fix: put it back", middle))
	want := `refused: paths: "package.json" in ` + middle + " is protected"
	if got := f.door(); got != want {
		t.Errorf("got  %s\nwant %s", got, want)
	}
}

// Files are counted as each commit is read: the second one, with a protected path, is never listed.
func TestFilesAreCountedPerCommit(t *testing.T) {
	f := newFixture(t)
	var entries []entry
	for i := range maxFiles + 1 {
		entries = append(entries, entry{"100644", fmt.Sprintf("new/%d", i), "x\n"})
	}
	f.change(entries...)
	f.tree = f.treeOf(f.agent, f.tip, entry{"100644", "package.json", "{}\n"})
	f.offer(f.commit("fix: more", f.tip))
	if got, want := f.door(), "refused: size: 61 files are changed, more than 60"; got != want {
		t.Errorf("got  %s\nwant %s", got, want)
	}
}

func TestIsProtected(t *testing.T) {
	list, err := parseProtected("scripts/\r\n*.svelte\nsrc/ci-*\nexisting:e2e/\n!e2e/*.spec.ts\n!package.json/x\n")
	if err != nil {
		t.Fatal(err)
	}
	for _, test := range []struct {
		path           string
		existing, want bool
	}{
		{"src/a.ts", true, false},
		{".github/workflows/ci.yml", false, true},
		{"a/.Claude/x", false, true},
		{"docs/Claude.md", false, true},
		{"CLAUDE.local.md", false, true},
		{"compose.yaml", false, true},
		{"package.json/x", false, true},
		{"sub/bun.lock", false, true},
		{"pnpm-lock.yaml", false, true},
		{"app/gradle.lockfile", false, true},
		{"src/packages.lock.json", false, true},
		{"Dockerfile.dev", false, true},
		{"a/deploy.SH", false, true},
		{"scripts/a/b.ts", false, true},
		{"src/scripts/a.ts", false, false},
		{"src/X.Svelte", false, true},
		{"src/ci-a/b.ts", false, true},
		{"e2e/helper.ts", true, true},
		{"e2e/helper.ts", false, false},
		{"e2e/a.spec.ts", true, false},
		{"e2e/a.spec.ts/helper.ts", true, true},
		{"e2e/sub/a.spec.ts", true, true},
	} {
		if got := isProtected(test.path, test.existing, list); got != test.want {
			t.Errorf("%s, existing %v: %v", test.path, test.existing, got)
		}
	}
}

func TestProtectedListIsStrict(t *testing.T) {
	for _, text := range []string{"", "!a/b", "a/**", "{a,b}", "[id]", "/a", "a//", "../a", "a:b", "a\n!b", "existing:!a", `a\b`, "guard/ # why", "a/, b/", "a,b", "a#b"} {
		if _, err := parseProtected(text); err == nil {
			t.Errorf("%q was accepted", text)
		}
	}
}

func TestHasWord(t *testing.T) {
	for _, test := range []struct {
		word, text string
		want       bool
	}{
		{"stra\u00dfe.example", "STRASSE.EXAMPLE", true},
		{"\u03bf\u03b4\u03bf\u03c2", "\u039f\u0394\u039f\u03a3", true},
		{"istanbul", "\u0130STANBUL", true},
		{"\u0130stanbul", "istanbul", true},
		{"home.example", "home\x01.ex\x7fam\u0085ple", true},
		{"home.example", "home\n.example", false},
		{"Jane  Doe", "jane\u00a0 \n\tdoe", true},
		{"Jane Doe", "jane\u2800doe", true},
		{"home.example", "home\t.example", false},
	} {
		if got := hasWord(test.text, []string{fold(test.word)}); got != test.want {
			t.Errorf("%q in %q: %v", test.word, test.text, got)
		}
	}
}

func TestIsTest(t *testing.T) {
	for name, want := range map[string]bool{
		"src/a.test.ts": true, "a_test.go": true, "tests/x": true, "E2E/a.ts": true, "src/UserTest.php": true, "src/latest.php": false, "src/contest.ts": false,
	} {
		if got := testPath.MatchString(name); got != want {
			t.Errorf("%s: %v", name, got)
		}
	}
}

func TestCheckBody(t *testing.T) {
	const char = "has a character that is no letter, digit or punctuation (a tab, an emoji, an arrow, or an invisible one)"
	const (
		footer = "contains the title of the door's own footer"
		fence  = "has a code block that is not closed, or a fence that is not three backticks at the start of a line, with a common language or none"
	)
	for text, want := range map[string]string{
		"## What\n- [x] `a = b` \u2013 \u00dcbung, \u65e5\u672c\u8a9e (1 & 2) # no number": "",
		strings.Repeat("a", maxBody+1): "has more than 8192 bytes",
		"a\tb":                         char, "a\rb": char, "a\x7fb": char, "\u202eabc": char, "a\u200bb": char, "\ue000": char, "\u2192": char, "a\ufe0f": char, "\u3164": char, "\u00a0": char,
		"<b>": "contains <", "\uff1cb": char, "@a": "contains @", "![a]": "contains ![", "[a](b)": "contains ](", "[a]: b": "contains ]:",
		"ftp://a": "contains ://", "WWW.a": "contains www.", "a#1": "contains # before a digit", "\uff03\uff11": "contains # before a digit", "gh-1": "contains GH- before a digit",
		`a\b`: "contains a backslash", "&commat;a": "contains an HTML entity",
		"CVE-2024-1": "contains a CVE or GHSA number", "ghsa-a": "contains a CVE or GHSA number",
		":shipit:": "contains an emoji code", ":+1:": "contains an emoji code", ":100:": "contains an emoji code", "a:1234:": "contains an emoji code", "10 \u00b5s": "",
		"\u0415xisting": "contains a word of two alphabets", "ch\u03b1nged": "contains a word of two alphabets", "\u0395xisting": "contains a word of two alphabets", "ch*\u0430*nged": "contains a word of two alphabets", "te\u057dts": "contains a word of two alphabets", "GitHub\u306e": "", "ch\u1f70nged": "contains a word of two alphabets", "x\u0301\u0430": "contains a word of two alphabets", "ab\u03f3ab": "contains a word of two alphabets", "\u1d26a": "contains a word of two alphabets", "a1\u0430": "contains a word of two alphabets", "\u039cike": "contains a word of two alphabets", "10 \u03bcs": "contains a word of two alphabets", "the \u03b1-value of \u041c\u0438\u0440": "", "ch\u00e1nged existing t\u00e9sts ch\u00e1nged": footer, "$$\na\n$$": "contains $", "\u041f\u0440\u0438\u0432\u0435\u0442 all": "", "at 12:30:45": "",
		"existing Tests changed: none": footer, "Existing  tests\nchanged": footer, "Exi**sting** `tests` _changed_": footer,
		"```sh\na\n```\nb\n```\n```": "",
		"```\na":                     fence, "- a\n  ```\n```\nb": fence, "````\n```": fence, "~~~": fence, "```mermaid\n```": fence, "```math\n```": fence, "```a```\nb": fence, "```\na\n```sh": fence,
	} {
		if got := checkBody(text); got != want {
			t.Errorf("%.40q: got %q, want %q", text, got, want)
		}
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
	if _, err := (repo{ctx: t.Context(), git: f.git, dir: f.clone}).run(nil, "cat-file", "blob", blob); err == nil {
		t.Error("more output than allowed was accepted")
	}
}

func TestArguments(t *testing.T) {
	const valid = "check -projects /p -clones /c -quarantine /q -words /w -git /g -off /none/o /request"
	if code, out := command(https, strings.Fields(valid)...); code != 1 || !strings.HasPrefix(out, "refused: off: ") {
		t.Fatalf("the valid ones: exit code %d, output %q", code, out)
	}
	// One fault each.
	for from, to := range map[string]string{
		"-projects /p": "", "-clones /c": "", "-quarantine /q": "", "-git /g": "", "-off /none/o": "", " /request": "",
		"/p": "p", "/c": "c", "/q": "q", "/w": "w", "/g": "g", "/none/o": "o", "/request": "request", "-words": "-unknown", "check": "check -owner -1",
	} {
		args := strings.Fields(strings.Replace(valid, from, to, 1))
		if code, out := command(https, args...); code != 2 || out != "" {
			t.Errorf("%q: exit code %d, output %q", args, code, out)
		}
	}
}

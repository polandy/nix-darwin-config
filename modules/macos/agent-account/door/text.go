package main

import (
	"bytes"
	"net/netip"
	"os"
	"regexp"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"

	"golang.org/x/text/cases"
	"golang.org/x/text/unicode/norm"
)

const (
	maxBody     = 8 << 10
	footerTitle = "Existing tests changed"
)

var (
	subject = regexp.MustCompile(`^(feat|fix|docs|refactor|test|chore|perf|style)(\([a-z0-9-]{1,40}\))?: [a-z][A-Za-z0-9 ,.'/_-]{0,90}$`)
	// What GitHub turns into a link, an image, a mention or HTML; an entity or a backslash could hide one of them.
	marks = []struct {
		name  string
		found *regexp.Regexp
	}{
		{"www.", regexp.MustCompile(`(?i)www\.`)},
		{"GH- before a digit", regexp.MustCompile(`(?i)gh-\p{Nd}`)},
		{"# before a digit", regexp.MustCompile(`#\p{Nd}`)},
		{"<", regexp.MustCompile(`<`)},
		{"@", regexp.MustCompile(`@`)},
		{"![", regexp.MustCompile(`!\[`)},
		{"](", regexp.MustCompile(`\]\(`)},
		{"]:", regexp.MustCompile(`\]:`)},
		{"://", regexp.MustCompile(`://`)},
		{"$", regexp.MustCompile(`\$`)},
		{"a backslash", regexp.MustCompile(`\\`)},
		{"an HTML entity", regexp.MustCompile(`&#?[A-Za-z0-9]+;`)},
		{"a CVE or GHSA number", regexp.MustCompile(`(?i)cve-\p{Nd}|ghsa-`)},
		{"an emoji code", regexp.MustCompile(`(?i):[a-z0-9_+-]*[a-z_+-][a-z0-9_+-]*:|:(100|1234):`)},
	}
	// GitHub draws some languages, such as mermaid, instead of showing them.
	fence = regexp.MustCompile("^```(|bash|console|css|diff|go|html|js|json|jsx|nix|php|python|sh|sql|svelte|text|toml|ts|tsx|yaml)$")
)

func findMark(text string) string {
	for _, mark := range marks {
		if mark.found.MatchString(text) {
			return "contains " + mark.name
		}
	}
	return ""
}

// checkSubject returns what is wrong with a title or a commit message.
func checkSubject(line string) string {
	if !subject.MatchString(line) {
		return `is not one line like "fix(scope): what it does", in plain letters, without a sign such as # or @`
	}
	return findMark(line)
}

// checkBody returns what is wrong with the text of a PR.
func checkBody(text string) string {
	if len(text) > maxBody {
		return "has more than 8192 bytes"
	}
	normal := norm.NFKC.String(text)
	for _, r := range text + normal {
		switch {
		case r == '\n' || r >= ' ' && r <= '~':
		case r < unicode.MaxASCII,
			!unicode.In(r, unicode.L, unicode.M, unicode.N, unicode.P),
			invisible(r):
			return "has a character that is no letter, digit or punctuation (a tab, an emoji, an arrow, or an invisible one)"
		}
	}
	if strings.Contains(letters(shown(text)), letters(footerTitle)) {
		return "contains the title of the door's own footer"
	}
	if slices.ContainsFunc(strings.FieldsFunc(shown(strings.ReplaceAll(text, micro, "")), betweenWords), mixesAlphabets) {
		return "contains a word of two alphabets"
	}
	if !fencesClosed(normal) {
		return "has a code block that is not closed, or a fence that is not three backticks at the start of a line, with a common language or none"
	}
	return findMark(normal)
}

// micro is the micro sign, not the Greek letter that Unicode makes of it: that one could stand for an M.
const micro = "\u00b5"

func betweenWords(r rune) bool { return !unicode.IsLetter(r) && !unicode.IsDigit(r) }

func mixesAlphabets(word string) bool {
	latin, other := false, false
	for _, r := range word {
		latin = latin || unicode.Is(unicode.Latin, r)
		other = other || unicode.In(r, unicode.Cyrillic, unicode.Greek, unicode.Armenian)
	}
	return latin && other
}

// letters drops what Markdown does not show, such as emphasis and line ends.
func letters(text string) string {
	return strings.Map(func(r rune) rune {
		if unicode.IsLetter(r) {
			return unicode.ToLower(r)
		}
		return -1
	}, text)
}

// fencesClosed: an open code block would swallow the footer. Only the plainest fence is taken, so that Markdown cannot see it differently.
func fencesClosed(text string) bool {
	open := false
	for line := range strings.SplitSeq(text, "\n") {
		if !strings.Contains(line, "```") && !strings.Contains(line, "~~~") {
			continue
		}
		m := fence.FindStringSubmatch(line)
		if m == nil || open && m[1] != "" {
			return false
		}
		open = !open
	}
	return !open
}

// invisible characters show nothing and could split a word.
func invisible(r rune) bool {
	return unicode.In(r, unicode.Cf, unicode.Other_Default_Ignorable_Code_Point, unicode.Variation_Selector)
}

// fold makes spellings of a word equal: case, width, accents, spaces, characters that show nothing.
func fold(text string) string {
	plain := strings.Map(func(r rune) rune {
		if invisible(r) || unicode.Is(unicode.Mn, r) || unicode.IsControl(r) && r != '\n' && r != '\t' {
			return -1
		}
		if r == '\u2800' { // An empty Braille cell looks like a space.
			return ' '
		}
		return r
	}, norm.NFKD.String(cases.Fold().String(norm.NFKD.String(text))))
	return strings.Join(strings.Fields(plain), " ")
}

var markdown = strings.NewReplacer("*", "", "_", "", "~", "", "`", "", ">", "")

// shown is text as fold leaves it, without the signs of emphasis and quotes: they could split a word unseen.
func shown(text string) string {
	return strings.Join(strings.Fields(markdown.Replace(fold(text))), " ")
}

func hasWord(text string, words []string) bool {
	text = fold(text)
	for _, word := range words {
		if strings.Contains(text, word) {
			return true
		}
	}
	return false
}

// readWords reads lists of one word per line; every list must hold one.
func readWords(files []string) (words []string, err error) {
	for _, file := range files {
		data, err := os.ReadFile(file)
		if err != nil {
			return nil, refuse("words", "a list of private words cannot be read")
		}
		if !utf8.Valid(data) || bytes.ContainsFunc(data, func(r rune) bool { return invisible(r) || unicode.IsControl(r) && !unicode.IsSpace(r) }) {
			return nil, refuse("words", "a list of private words is not plain UTF-8")
		}
		before := len(words)
		for line := range strings.Lines(string(data)) {
			line, _, _ = strings.Cut(line, "#")
			line = strings.TrimSpace(line)
			if prefix, err := netip.ParsePrefix(line); err == nil {
				line = prefix.Addr().String()
			}
			if line != "" {
				words = append(words, fold(line))
			}
		}
		if len(words) == before {
			return nil, refuse("words", "a list of private words is empty")
		}
	}
	if len(words) == 0 {
		return nil, refuse("words", "there is no list of private words")
	}
	return words, nil
}

package main

import (
	"net/netip"
	"os"
	"regexp"
	"strings"
	"unicode"

	"golang.org/x/text/unicode/norm"
)

const (
	maxBody     = 8 << 10
	footerTitle = "Existing tests changed"
)

var (
	subject = regexp.MustCompile(`^(feat|fix|docs|refactor|test|chore|perf|style)(\([a-z0-9-]+\))?: [a-z][A-Za-z0-9 ,.'/_-]{0,90}$`)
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
		{"a backslash", regexp.MustCompile(`\\`)},
		{"an HTML entity", regexp.MustCompile(`&#?[A-Za-z0-9]+;`)},
		{"the title of the door's own footer", regexp.MustCompile(`(?i)` + footerTitle)},
	}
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
			unicode.In(r, unicode.Other_Default_Ignorable_Code_Point, unicode.Variation_Selector):
			return "has a character that is no letter, digit or punctuation (a tab, an emoji, an arrow, or an invisible one)"
		}
	}
	return findMark(normal)
}

// fold makes spellings of a word equal: case, width, and accents in one character or two.
func fold(text string) string { return strings.ToLower(norm.NFKD.String(text)) }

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

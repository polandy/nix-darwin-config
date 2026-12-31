package main

import (
	"net/url"
	"strings"

	"golang.org/x/net/html"
)

var (
	// What is no text, or only the way around the site.
	skipped = map[string]bool{"script": true, "style": true, "noscript": true, "template": true, "svg": true, "iframe": true, "object": true, "nav": true, "footer": true, "select": true, "textarea": true}
	blocks  = map[string]int{"p": 2, "div": 1, "section": 2, "article": 2, "main": 2, "header": 1, "ul": 1, "ol": 1, "dl": 1, "dt": 1, "dd": 1, "table": 2, "tr": 1, "blockquote": 2, "figure": 1, "form": 1, "br": 1, "hr": 2, "pre": 2, "li": 1,
		"h1": 2, "h2": 2, "h3": 2, "h4": 2, "h5": 2, "h6": 2}
)

type page struct {
	strings.Builder
	breaks int // line breaks at the end
	space  bool
	full   bool
}

func (p *page) put(s string) {
	if s == "" || p.full {
		return
	}
	if p.space && p.breaks == 0 {
		p.WriteByte(' ')
	}
	p.space = false
	// A short link becomes a full address, so the text can be much longer than the page.
	if room := max(0, maxPage-p.Len()); len(s) > room {
		s, p.full = strings.ToValidUTF8(s[:room], ""), true
	}
	p.WriteString(s)
	p.breaks = len(s) - len(strings.TrimRight(s, "\n"))
}

func (p *page) line(n int) {
	p.space = false
	if p.Len() == 0 {
		return
	}
	for ; p.breaks < n; p.breaks++ {
		p.WriteByte('\n')
	}
}

func (p *page) words(s string) {
	fields := strings.Fields(s)
	p.space = p.space || strings.TrimLeft(s, " \t\r\n") != s
	if len(fields) > 0 {
		p.put(strings.Join(fields, " "))
		p.space = strings.TrimRight(s, " \t\r\n") != s
	}
}

// readable goes through the tokens once and builds no tree, so nesting costs nothing. cut: there is more than maxPage of text.
func readable(source string, base *url.URL) (text string, cut bool) {
	var out page
	tokens := html.NewTokenizer(strings.NewReader(source))
	skip, depth, pre, title := "", 0, 0, false
	link := ""
	endLink := func() {
		if link != "" {
			out.put("](" + link + ")")
			link = ""
		}
	}
	for {
		kind := tokens.Next()
		if kind == html.ErrorToken || out.full {
			endLink()
			return strings.TrimSpace(out.String()), out.full
		}
		token := tokens.Token()
		name := token.Data
		start, end := kind == html.StartTagToken, kind == html.EndTagToken
		if skip != "" {
			if name == skip && start {
				depth++
			} else if name == skip && end {
				depth--
			}
			// Without this, a menu that never ends would hide the page.
			if depth == 0 || start && (name == "main" || name == "article") {
				skip = ""
			}
			continue
		}
		switch {
		case kind == html.TextToken && title:
			out.put("# " + strings.Join(strings.Fields(token.Data), " "))
		case kind == html.TextToken && pre > 0:
			out.put(token.Data)
		case kind == html.TextToken:
			out.words(token.Data)
		case start && skipped[name]:
			skip, depth = name, 1
		case name == "title" && (start || end):
			title = start
			out.line(2)
		case name == "a" && (start || end):
			endLink()
			if target := attribute(token, "href"); start && target != "" && target[0] != '#' {
				if u, err := base.Parse(target); err == nil && (u.Scheme == "http" || u.Scheme == "https") {
					link = u.String()
					out.put("[")
				}
			}
		case name == "img" && !end:
			out.words(attribute(token, "alt"))
		case (name == "td" || name == "th") && start:
			if out.breaks == 0 {
				out.words(" | ")
			}
		case blocks[name] > 0:
			endLink()
			out.line(blocks[name])
			if name == "pre" && start {
				pre++
			} else if name == "pre" && end {
				pre = max(0, pre-1)
			}
			if name == "li" && start {
				out.put("- ")
			}
			if len(name) == 2 && name[0] == 'h' && name[1] <= '6' && start {
				out.put(strings.Repeat("#", int(name[1]-'0')) + " ")
			}
		}
	}
}

func attribute(token html.Token, name string) string {
	for _, a := range token.Attr {
		if a.Key == name {
			return strings.TrimSpace(a.Val)
		}
	}
	return ""
}

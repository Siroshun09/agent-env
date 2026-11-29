package main

import (
	"net/url"
	"strings"

	"golang.org/x/net/html"
	"golang.org/x/net/html/atom"
)

// 中身を捨てる要素
var skipped = map[atom.Atom]bool{atom.Script: true, atom.Style: true, atom.Noscript: true, atom.Template: true, atom.Svg: true}

// 前後で改行する要素
var blocks = map[atom.Atom]bool{
	atom.Br: true, atom.P: true, atom.Div: true, atom.Li: true, atom.Tr: true, atom.Title: true, atom.Pre: true, atom.Blockquote: true,
	atom.H1: true, atom.H2: true, atom.H3: true, atom.H4: true, atom.H5: true, atom.H6: true,
	atom.Section: true, atom.Article: true, atom.Header: true, atom.Footer: true,
}

// htmlToText は、HTML の文字だけを取り出す。リンクは [文字](URL) にする（相対 URL は base で解決する）
func htmlToText(s string, base *url.URL) (string, error) {
	doc, err := html.Parse(strings.NewReader(s))
	if err != nil {
		return "", err
	}
	var b strings.Builder
	writeText(&b, doc, base)
	return tidy(b.String()), nil
}

func writeText(b *strings.Builder, n *html.Node, base *url.URL) {
	switch {
	case n.Type == html.TextNode:
		// HTML の中の改行は空白と同じ（改行するのはブロック要素だけ）
		b.WriteString(strings.ReplaceAll(n.Data, "\n", " "))
		return
	case n.Type != html.ElementNode && n.Type != html.DocumentNode:
		return // コメントなど
	case skipped[n.DataAtom]:
		return
	case n.DataAtom == atom.A:
		if href := linkURL(n, base); href != "" {
			var text strings.Builder
			writeChildren(&text, n, base)
			if t := strings.Join(strings.Fields(text.String()), " "); t != "" {
				b.WriteString(" [" + t + "](" + href + ") ")
			}
			return
		}
	}
	if blocks[n.DataAtom] {
		b.WriteString("\n")
		defer b.WriteString("\n")
	}
	writeChildren(b, n, base)
}

func writeChildren(b *strings.Builder, n *html.Node, base *url.URL) {
	for c := range n.ChildNodes() {
		writeText(b, c, base)
	}
}

// linkURL は、<a> のリンク先の絶対 URL を返す。href が無いときや、http と https 以外（javascript: など）は空
func linkURL(n *html.Node, base *url.URL) string {
	for _, a := range n.Attr {
		if a.Key != "href" {
			continue
		}
		u, err := base.Parse(strings.TrimSpace(a.Val))
		if err != nil || (u.Scheme != "http" && u.Scheme != "https") {
			return ""
		}
		return u.String()
	}
	return ""
}

// tidy は、行ごとに続く空白を 1 つにまとめ、空の行を除く
func tidy(s string) string {
	var lines []string
	for _, line := range strings.Split(s, "\n") {
		if line = strings.Join(strings.Fields(line), " "); line != "" {
			lines = append(lines, line)
		}
	}
	return strings.Join(lines, "\n")
}

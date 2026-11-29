package main

import (
	"net/url"
	"testing"
)

func TestHTMLToText(t *testing.T) {
	base, _ := url.Parse("https://example.com/docs/page.html")
	tests := []struct{ name, html, want string }{
		{"空白と改行", "<h1>Title</h1>\n<p>  hello\n\tworld </p><p>a<br/>b</p>", "Title\nhello world\na\nb"},
		{"文字参照", "<p>a &amp; b &lt;c&gt; &#x3042;</p>", "a & b <c> あ"},
		{"中身を捨てる要素", "<script>if (a<b) x='<p>no</p>'</SCRIPT><style>p{}</style><p>ok</p>", "ok"},
		{"コメントと DOCTYPE", "<!DOCTYPE html><!-- <p>no</p> --><p>ok</p>", "ok"},
		{"リンク", `see <a class="x" href="/x?a=1&amp;b=2">the <b>docs</b></a>, ok`, "see [the docs](https://example.com/x?a=1&b=2) , ok"},
		{"相対リンク", "<a\nhref=other.html>o</a><a href='//cdn.example.org/y'>y</a>", "[o](https://example.com/docs/other.html) [y](https://cdn.example.org/y)"},
		{"href の無いリンク", `<a name="top">top</a>`, "top"},
		{"文字の無いリンク", `<a href="/x"><img src="i.png"></a>text`, "text"},
		{"http 以外のリンク", `<a href="javascript:alert(1)">js</a> <a href="mailto:a@example.com">mail</a>`, "js mail"},
		{"リンクの中のブロック", `<li><a href="/x"><div>t</div><p>u</p></a></li>`, "[t u](https://example.com/x)"},
		{"閉じていない要素", "<p>ok</p><script>x", "ok"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got, err := htmlToText(tt.html, base); err != nil || got != tt.want {
				t.Errorf("got %q, %v, want %q", got, err, tt.want)
			}
		})
	}
}

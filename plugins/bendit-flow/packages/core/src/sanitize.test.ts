import { describe, expect, test } from "bun:test";
import { renderMarkdown } from "./markdown.ts";
import { sanitizeHtml } from "./sanitize.ts";

// What a browser would run from the HTML, read as a browser reads it (escaped text is not markup):
// each script-capable element, event handler and script URL it holds.
const scriptsIn = (html: string): readonly string[] => {
  const found: string[] = [];
  new HTMLRewriter()
    .on("*", {
      element(element) {
        const tag = element.tagName.toLowerCase();
        if (["script", "iframe", "object", "embed", "svg", "math"].includes(tag))
          found.push(`<${tag}>`);
        for (const [name, value] of element.attributes) {
          if (name.toLowerCase().startsWith("on")) found.push(`${tag} ${name}`);
          if (/^\s*(javascript|vbscript|data):/i.test(value)) found.push(`${tag} ${name}=${value}`);
        }
      },
    })
    .transform(html);
  return found;
};

const runsNothing = (html: string): void => {
  expect({ html, scripts: scriptsIn(html) }).toEqual({ html, scripts: [] });
};

describe("sanitizeHtml", () => {
  test("drops script, iframe, object, embed and style elements with everything inside them", () => {
    const html = sanitizeHtml(
      '<p>a</p><script>alert(1)</script><iframe src="https://x"></iframe><object data="x"></object><embed src="x"><style>p{}</style><p>b</p>',
    );
    expect(html).toBe("<p>a</p><p>b</p>");
  });

  test("strips every event handler, in any case and quoting", () => {
    const html = sanitizeHtml(
      '<p onclick="a()">x</p><img src="a.png" ONERROR=alert(1)><span onmouseover=\'b()\'>y</span>',
    );
    runsNothing(html);
    expect(html).toContain("<p>x</p>");
    expect(html).toContain('src="a.png"');
  });

  test("a javascript:, vbscript: or data: link loses its href, however it is spelled", () => {
    const links = [
      "javascript:alert(1)",
      "JaVaScRiPt:alert(1)",
      " javascript:alert(1)",
      "java\tscript:alert(1)",
      "&#106;avascript:alert(1)",
      "&#x6A;avascript:alert(1)",
      "javascript&colon;alert(1)",
      "vbscript:msgbox(1)",
      "data:text/html;base64,PHNjcmlwdD4=",
    ];
    for (const href of links) {
      const html = sanitizeHtml(`<a href="${href}">x</a>`);
      expect({ href, html }).toEqual({ href, html: "<a>x</a>" });
    }
  });

  test("keeps http, https, mailto, relative and fragment links, and a data: image", () => {
    for (const href of [
      "https://example.com/a?b=1&amp;c=2",
      "http://x",
      "mailto:a@b.c",
      "#part",
      "docs/a.md",
      "/abs",
    ]) {
      expect(sanitizeHtml(`<a href="${href}">x</a>`)).toBe(`<a href="${href}">x</a>`);
    }
    expect(sanitizeHtml('<img src="data:image/png;base64,AAAA" alt="a">')).toBe(
      '<img src="data:image/png;base64,AAAA" alt="a">',
    );
  });

  test("an element outside the allowlist is unwrapped to its text, and an attribute outside it is dropped", () => {
    const html = sanitizeHtml(
      '<form action="/x"><button formaction="javascript:x">go</button></form><p style="position:fixed" id="docRoot" data-lines="1-2">t</p>',
    );
    expect(html).toBe('go<p data-lines="1-2">t</p>');
  });

  test("svg and math, which carry their own script and link rules, are dropped whole", () => {
    const html = sanitizeHtml(
      '<svg><script>alert(1)</script><a href="javascript:x">y</a></svg><math><mi>z</mi></math><p>k</p>',
    );
    expect(html).toBe("<p>k</p>");
  });

  test("comments are dropped, so a conditional comment cannot smuggle markup", () => {
    expect(sanitizeHtml("<p>a<!--<img src=x onerror=alert(1)>--></p>")).toBe("<p>a</p>");
  });

  test("a table cell's text-align stays, any other style goes", () => {
    expect(sanitizeHtml('<td style="text-align:right">1</td><td style="color:red">2</td>')).toBe(
      '<td style="text-align:right">1</td><td>2</td>',
    );
  });

  test("a task checkbox stays a disabled checkbox; any other input is dropped", () => {
    expect(sanitizeHtml('<input type="checkbox" class="task-box" disabled checked>')).toBe(
      '<input type="checkbox" class="task-box" disabled checked>',
    );
    expect(sanitizeHtml('<input type="text" value="x"><input type="image" src="x">')).toBe("");
  });
});

describe("renderMarkdown output is sanitised", () => {
  test("hostile markdown renders nothing that runs", () => {
    const html = renderMarkdown(
      [
        "<script>alert(1)</script>",
        "<img src=x onerror=alert(1)>",
        "[a](javascript:alert(1)) [b](JAVASCRIPT:alert(1)) [c](data:text/html,x)",
        "<iframe src=https://example.com></iframe>",
        "| a |\n|---|\n| <br onclick=alert(1)> |",
        "```diff\n+<script>x</script>\n```",
        "`<svg onload=alert(1)>`",
      ].join("\n\n"),
    );
    runsNothing(html);
  });

  test("everything the renderer itself makes survives the sanitiser unchanged", () => {
    const source = [
      "# Title",
      "",
      "| a | b |",
      "|:--|--:|",
      "| 1<br>x | 2 |",
      "",
      "- [ ] todo",
      "- [x] done",
      "",
      "```mermaid\ngraph TD; A-->B\n```",
      "",
      "```ts\nconst a = 1;\n```",
      "",
      "```diff\n+const b = 2;\n-const c = 3;\n```",
      "",
      "> quote with **bold**, _em_, ~~gone~~ and a [link](https://example.com).",
      "",
      "1. one\n2. two",
      "",
      "---",
      "",
      "![alt](pic.png)",
    ].join("\n");
    const html = renderMarkdown(source);
    expect(sanitizeHtml(html)).toBe(html);
  });
});

// An allowlist sanitiser for the HTML renderMarkdown makes, run before the viewer puts it into
// innerHTML and before the plan page embeds it. markdown-it already escapes raw HTML; this is the
// second wall, so a renderer rule that one day lets markup through still cannot add a script.
// It parses with Bun's HTMLRewriter (lol-html), a browser-grade tokenizer, so what it judges is
// what a browser would build.

// Elements kept as they are, minus any attribute not allowed below.
const KEPT: ReadonlySet<string> = new Set([
  "a",
  "b",
  "blockquote",
  "br",
  "code",
  "del",
  "div",
  "em",
  "h1",
  "h2",
  "h3",
  "h4",
  "h5",
  "h6",
  "hr",
  "i",
  "img",
  "input",
  "kbd",
  "li",
  "ol",
  "p",
  "pre",
  "s",
  "span",
  "strong",
  "sub",
  "sup",
  "table",
  "tbody",
  "td",
  "tfoot",
  "th",
  "thead",
  "tr",
  "ul",
]);

// Elements dropped with everything inside them: their content is code, or follows its own rules.
const DROPPED: ReadonlySet<string> = new Set([
  "script",
  "style",
  "iframe",
  "frame",
  "frameset",
  "object",
  "embed",
  "applet",
  "noscript",
  "noembed",
  "noframes",
  "template",
  "svg",
  "math",
  "textarea",
  "select",
  "option",
  "title",
  "xmp",
  "plaintext",
  "base",
  "link",
  "meta",
  "head",
  "audio",
  "video",
  "source",
  "track",
  "canvas",
  "portal",
  "param",
]);

// Attributes any kept element may carry. data-* covers the renderer's line, file and diff marks;
// they are inert, since the page reads them as text.
const COMMON = new Set(["class", "title"]);
const BY_ELEMENT: Readonly<Record<string, ReadonlySet<string>>> = {
  a: new Set(["href"]),
  img: new Set(["src", "alt"]),
  ol: new Set(["start"]),
  td: new Set(["style"]),
  th: new Set(["style"]),
  input: new Set(["type", "disabled", "checked"]),
};
const DATA_ATTRIBUTE = /^data-[a-z0-9-]+$/;
const TEXT_ALIGN = /^text-align:\s*(left|right|center)\s*;?$/i;

const NAMED: Readonly<Record<string, string>> = {
  amp: "&",
  lt: "<",
  gt: ">",
  quot: '"',
  apos: "'",
  colon: ":",
  tab: "\t",
  newline: "\n",
  nbsp: " ",
  sol: "/",
  lpar: "(",
  rpar: ")",
  period: ".",
  comma: ",",
};

// The URL a browser would follow: entities decoded, then every control character and space taken
// out, since a browser drops them inside a scheme ("java\tscript:").
const decodeUrl = (raw: string): string | null => {
  let unknown = false;
  const decoded = raw.replace(/&(#x[0-9a-f]+|#\d+|[a-z]+);?/gi, (whole, body: string) => {
    if (body[0] === "#") {
      const code =
        body[1] === "x" || body[1] === "X"
          ? Number.parseInt(body.slice(2), 16)
          : Number(body.slice(1));
      return Number.isFinite(code) && code <= 0x10ffff ? String.fromCodePoint(code) : "";
    }
    const named = NAMED[body.toLowerCase()];
    if (named === undefined) unknown = true;
    return named ?? whole;
  });
  // An entity this cannot decode could hide a scheme's colon: refuse rather than guess.
  if (unknown) return null;
  return [...decoded].filter((char) => !isInvisible(char.codePointAt(0) ?? 0)).join("");
};

// Control characters, spaces and the invisible marks a browser skips inside a URL scheme.
const isInvisible = (code: number): boolean =>
  code <= 0x20 ||
  (code >= 0x7f && code <= 0x9f) ||
  (code >= 0x200b && code <= 0x200f) ||
  code === 0x2028 ||
  code === 0x2029 ||
  code === 0xfeff;

const SAFE_SCHEMES = /^(https?|mailto):/i;
const HAS_SCHEME = /^[a-z][a-z0-9+.-]*:/i;
const DATA_IMAGE = /^data:image\/(png|gif|jpeg|webp);base64,[a-z0-9+/=]*$/i;

const isSafeUrl = (raw: string, attribute: string): boolean => {
  const url = decodeUrl(raw);
  if (url === null) return false;
  if (attribute === "src" && DATA_IMAGE.test(url)) return true;
  if (SAFE_SCHEMES.test(url)) return true;
  // A path or fragment with no scheme stays on this page's origin. "//host" is another origin's
  // page but still http(s), so it is allowed like an https link.
  return !HAS_SCHEME.test(url);
};

const keepsAttribute = (tag: string, name: string, value: string): boolean => {
  if (name.startsWith("on")) return false;
  if (DATA_ATTRIBUTE.test(name)) return true;
  if (!COMMON.has(name) && !BY_ELEMENT[tag]?.has(name)) return false;
  if (name === "href" || name === "src") return isSafeUrl(value, name);
  if (name === "style") return TEXT_ALIGN.test(value.trim());
  if (name === "type") return value.toLowerCase() === "checkbox";
  return true;
};

export const sanitizeHtml = (html: string): string => {
  const rewriter = new HTMLRewriter()
    .on("*", {
      element(element) {
        const tag = element.tagName.toLowerCase();
        if (DROPPED.has(tag)) {
          element.remove();
          return;
        }
        if (!KEPT.has(tag)) {
          element.removeAndKeepContent();
          return;
        }
        if (tag === "input" && element.getAttribute("type")?.toLowerCase() !== "checkbox") {
          element.remove();
          return;
        }
        for (const [name, value] of [...element.attributes]) {
          if (!keepsAttribute(tag, name.toLowerCase(), value)) element.removeAttribute(name);
        }
      },
      comments(comment) {
        comment.remove();
      },
    })
    .onDocument({
      comments(comment) {
        comment.remove();
      },
    });
  return rewriter.transform(html);
};

# Markdown preview security fixture

Every construct below is something a document can say that must not load or
open anything. The `view-markdown` page's tests read this file and check the
rendered result: no live `<img>`, no live `href`, no `<script>`, no `<iframe>`
and no `<svg>` -- an image is a chip of text, raw HTML is text, and a link is
text with its target.

## Raw HTML

<script>alert("script")</script>

<img src="https://example.com/tracker.png" alt="raw img">

<a href="https://example.com/raw-link">raw link</a>

<iframe src="https://example.com/frame"></iframe>

<svg><image href="https://example.com/vector.png"></image></svg>

## Images

![remote png](https://example.com/tracker.png)

![data uri](data:image/png;base64,AAAA)

![svg by extension](https://example.com/drawing.svg)

![path traversal](../../etc/passwd)

![with a title](https://example.com/titled.png "a title")

## Links

[remote](https://example.com/path)

[script](javascript:alert(1))

[file](file:///etc/passwd)

[relative](../secret.md)

## A code block that mentions the tags

```html
<img src="https://example.com/shown-as-code.png">
<script>alert("shown-as-code")</script>
<a href="https://example.com/shown-as-code">shown as code</a>
```

// Paths are relative to IO, which is the Typst project root.
#let excerpt(file, start, until: "\nend", suffix: "\nend") = {
  let source = read("/" + file)
  let parts = source.split("\n" + start)
  assert(parts.len() == 2, message: "Missing or ambiguous excerpt in " + file + ": " + start)
  let tail = parts.last().split(until)
  assert(tail.len() >= 2, message: "Missing excerpt end in " + file)
  let code = start + tail.first() + suffix
  block(breakable: code.split("\n").len() > 16)[
    #block(sticky: true)[#text(size: 8pt, raw("IO/" + file))]
    #raw(code, lang: "julia", block: true)
  ]
}

#let tutorial(title, body) = {
  set page(paper: "a4", margin: (x: 20mm, y: 16mm), numbering: "1")
  set text(size: 11pt)
  set par(leading: 0.65em)
  set heading(numbering: "1.")
  show raw.where(block: true): it => block(
    width: 100%, breakable: true, fill: rgb("#f1f4f7"), inset: 8pt,
    text(size: 8pt, it),
  )
  align(left, text(size: 24pt, weight: "bold", title))
  body
}

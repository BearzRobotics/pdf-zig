# pdf.js's scripting

These files are **not part of pdf-zig's own code.** They are the form scripting of
[pdf.js](https://github.com/mozilla/pdf.js) 6.5.438, copied unmodified: `src/scripting_api/`
and the two files of `src/shared/` that it imports. Copyright the Mozilla Foundation and
others, under the Apache License 2.0 (`LICENSE`, and the notice in each file).

Only the optional module `pdf_js` contains them. As with `pdf_openssl` (decision 0006), a
program that includes it distributes the whole under version 3 of the LGPL, since Apache-2.0
code cannot be combined with version 2.1.

`python3 test/tools/pdfjs-check.py PDFJS_SOURCE_DIR` compares them with a copy of that
release. To move to another release, copy the files again, run it, and change this file.

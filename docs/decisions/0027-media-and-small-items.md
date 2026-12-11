# 0027: Media, and the small things to report

Status: **accepted** by the maintainer, 2026-12-10. The rest of stage 7's core set (`docs/ROADMAP.md`).

## Problem

A viewer cannot learn that a page holds sound, video or a 3D model, or get its data. Page
transitions, thumbnails, article threads and portfolios are not reported either.

## Proposal

All in the core library, read only, one commit per step, with tests, a safeguard check and viewer
notes. pdf-zig plays and draws none of it; the viewer does.

### A. Media (`media.zig`)

`media.list(page)` gives each media annotation: its object number, rectangle, kind, and its
**streams**, each with a name, the content type the file claims, and a way to extract it under a
size limit, as `attachments.extract` does.

| Kind | Read |
|---|---|
| Sound | the stream and its rate, channels, bits and encoding |
| Movie | the file, aspect, rotation, poster, and the activation settings |
| Screen | its renditions (media clips, selectors followed within bounds), reached from its actions |
| 3D | the stream and its subtype (U3D or PRC), and the default view's name |
| Rich media | the assets by name, and each configuration's type |

A file given **by name or address and not embedded** is reported as that text. Nothing is
opened or fetched.

### B. Small items

- `pages`: the transition (`Trans`) and display time (`Dur`).
- `image`: the page's thumbnail (`Thumb`), decoded like any image.
- Article threads: each thread's information and its beads' pages and rectangles, with loops
  ending the walk.
- Portfolios: the catalog's `Collection` (schema, sort, view, first document); the files are
  already listed by `attachments`.

### As built: A

`media.list(arena, &doc, page)` and `media.extract(arena, &doc, item, max_bytes)`. Each piece of
content is an **item**: a stream (`stream`) or a name or address that is not embedded
(`external`). A stream whose data is said to be in another file counts as the latter. For a
screen, renditions are those of the rendition actions under `/A` and `/AA`, through `/Next`,
selectors and clip sections, each rendition object walked once, the walk bounded and identical items listed once. Not read:
media players and permissions, screen parameters, and the contents of 3D and rich media data.
Tested with files made by the tests only; no outside tool was compared.

### As built: B

`pages.presentation(&doc, page)` (display time and transition), `image.thumbnail(&doc, page)` (an
image for `image.decode`), `thread.list(arena, &doc, page_list)` and
`portfolio.read(arena, &doc)`. Beyond the proposal, a portfolio also gives each file's values for
the schema's columns, from its collection item: without them the columns say nothing. A
thread's walk ends at any bead already listed. Not read: portfolio folders and navigators
(ISO 32000-2), and a page's `/B` array.

## Testing

Files made by the tests, from the standard's tables; every list bounded; allocation failure;
`attachments`-style extraction limits. Outside checks where a tool lists the same thing.

## Alternatives

Handing back raw dictionaries and leaving the viewer to walk renditions: less code here, and
each viewer would repeat the bounds and the loop checks.

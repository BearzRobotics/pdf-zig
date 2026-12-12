# pdf-zig against the standard

Draft of 2026-12-10, for 0.13.0, by chapter of ISO 32000-1:2008. It was put together from
`docs/architecture.md`, `docs/ROADMAP.md` and a search of the sources for the keys of each
feature. **It is not a clause-by-clause audit,** and PDF 2.0's own additions are listed only
where noted.

**Yes:** done. **Partly:** the gap is named. **No:** nothing is read or written, beyond the
plain objects being reachable through the library.

## 7: Syntax

| Area | State | Gap |
|---|---|---|
| Objects, file structure, cross-reference and object streams, incremental update, repair | Yes | |
| Filters (7.4) | Partly | some JPX (more than 16 bits, part 2), some JPEG (arithmetic, lossless, 12-bit) and some JBIG2 are handed to the caller |
| Linearization (annex F) | Partly | read as an ordinary file; never written |
| Encryption (7.6) | Partly | writes AES-256 only; certificate files are read, not written |
| Functions (7.10) | Yes | |
| Extensions (7.12) | Partly | written for signing only |

## 8 and 10: Graphics and rendering

| Area | State | Gap |
|---|---|---|
| Paths, clipping, graphics state, forms, patterns, shadings | Yes | meshes become triangles |
| Colour spaces and ICC (8.6) | Yes | converts to sRGB only |
| Images (8.9) | Partly | the codecs above; alternate images are not read |
| Optional content (8.11) | Yes | |
| Overprint and transfer functions | Yes | passed to the renderer |
| Halftones, black generation, undercolour removal | No | matter for print only |

## 9: Text

| Area | State | Gap |
|---|---|---|
| Fonts, encodings, CMaps, vertical writing, `ToUnicode` | Yes | CJK data is in `pdf_cjk` |
| Embedding fonts in new documents | Partly | TrueType only: no CFF outlines or collections, no shaping |
| Text clipping | Partly | passed on as runs; the library has no outlines for it |

## 11: Transparency

| Area | State | Gap |
|---|---|---|
| Blend modes, groups, soft masks | Partly | a group's colour space is not honoured, `AIS` is not read |

## 12: Interactive features

| Area | State | Gap |
|---|---|---|
| Viewer preferences, outlines, page labels, destinations | Yes | |
| Annotations (12.5) | Partly | listing, editing and appearances for the common types; the rest need their own appearance |
| Actions (12.6) | Partly | read and reported wherever they sit, none performed; form scripts run in `pdf_js`; the target dictionary of `GoToE` is not read |
| Forms (12.7) | Partly | no FDF or XFA |
| Signatures (12.8) | Partly | not PAdES validation; nothing is fetched |
| Page transitions (12.4.4) | Partly | read (`pages.presentation`); drawing them is the viewer's |
| Measurement, document requirements (12.9, 12.10) | No | |

## 13: Multimedia and 3D

| Area | State | Gap |
|---|---|---|
| Sound, movies, renditions, screen annotations, 3D, rich media | Partly | listed with their data (`media`); nothing is played or drawn, and media players, permissions and 3D views beyond the default one's name are not read |

## 14: Document interchange

| Area | State | Gap |
|---|---|---|
| Metadata and document information (14.3) | Yes | |
| Marked content (14.6) | Partly | what layers and `ActualText` need |
| Logical structure and tagged PDF (14.7, 14.8) | Reading | the tree, role maps, attributes, reading order and alternate text (decision 0030); nothing is written, and `/IDTree`, `/ParentTree` and structure destinations are not used |
| Embedded files (7.11) | Yes | |
| Associated files, portfolios, document parts (PDF 2.0 and extensions) | Partly | portfolios' view, columns, sort order and values (`portfolio`); not folders or navigators, associated files or document parts |
| Thumbnails, article threads | Yes | `image.thumbnail`, `thread.list` |
| Web capture, prepress (14.10, 14.11) | No | trapping, OPI, printer's marks, PDF/X |
| PDF/A and PDF/UA (other standards) | No | |

## Not part of the standard

JavaScript (12.6.4.16 only names the action; the language and Acrobat's objects are defined
elsewhere), removing content for good (redaction), and drawing pixels, which is
pdfrender-zig's and the viewer's.

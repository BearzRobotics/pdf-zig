# 0024: XMP metadata, viewer preferences, opening destination and layers

Status: **accepted** by the maintainer, 2026-12-09. Section 3 of "Left to do" (`docs/ROADMAP.md`).

## Problem

Things a viewer shows around the page are not read:

- the **XMP packet** of the catalog (14.3.2): newer files keep the title, authors and dates there,
  and `docinfo.read` only reads the information dictionary;
- the catalog's **viewer preferences**, page layout and page mode (12.2), and the **open action**: where
  the file wants to open, and whether it asks for the reading direction right to left;
- **layers** (optional content, 8.11): they are applied as the file's default configuration, but a
  viewer cannot list them or turn one on or off, and visibility expressions and automatic usage
  rules are not applied.

## Proposal

No actions are run anywhere here; everything is read and handed over as data.

### A. XMP (`src/xmp.zig`)

- `xmp.read(a, doc) ?Xmp`: the catalog's `/Metadata` stream (at most 1 MiB) as raw bytes, and the
  common properties found in it as UTF-8: `dc:title`, `dc:creator` (a list), `dc:description`,
  `dc:subject` (a list), `dc:language`, `xmp:CreatorTool`, `xmp:CreateDate`, `xmp:ModifyDate`,
  `pdf:Producer`, `pdf:Keywords`, and the PDF/A part and conformance (`pdfaid`), which only report.
- A small reader of the XML subset XMP uses, written for hostile input: bounded depth, size and
  count; no DTD, no external entities (a `<!DOCTYPE` ends the reading); the five predefined and the
  numeric character references; properties as elements or as attributes of `rdf:Description`;
  `rdf:Alt` with `x-default` preferred, `rdf:Seq` and `rdf:Bag`.
- `docinfo.read` is unchanged. `xmp.read` is separate: a viewer chooses, and the standard says which
  wins only for PDF 2.0, where the information dictionary is deprecated.
- Not written: setting XMP stays out; `compose.Builder.setInfo` is as it is.

### B. Viewer preferences and the opening destination (`src/viewer.zig`)

- `viewer.read(a, doc, page_list) Viewer`: `page_layout` and `page_mode` (enums, with the standard's
  defaults), the booleans of `/ViewerPreferences` (`HideToolbar`, `HideMenubar`, `HideWindowUI`,
  `FitWindow`, `CenterWindow`, `DisplayDocTitle`), `non_full_screen_page_mode`, `direction`
  (`l2r` or `r2l`), `print_scaling`, `duplex`, `pick_tray_by_pdf_size`, `num_copies`,
  `print_page_ranges`, and `open: ?Open`.
- `Open` is the `/OpenAction`: a destination (`outline.Destination`, with its zoom kind if the file
  gives one), or for any other action its type, as `link.Target` does. Nothing is run.
- Unknown values give the standard's default; nothing fails.

### C. Layers (`src/layers.zig`)

- `layers.list(a, doc) []Layer`: each optional content group's object number, name, intent, whether
  it is on in the default configuration, whether the file locks it (`/Locked`), its usage
  (`View`/`Print`/`Export` state), and the **order** the file gives (`/Order`, with nested groups and
  labels) and its radio-button groups (`/RBGroups`).
- **Toggling is for the session:** `Renderer.setLayer(num, on)` overrides the default for this
  renderer and `Renderer.layerOn(num)` reads it. Turning one on in a radio-button group turns the
  others off; a locked layer is refused. The file is not changed (saving a changed configuration is
  not proposed here).
- **Visibility expressions** (`/VE` of a membership dictionary: `And`, `Or`, `Not`) and the policy
  `/P` are evaluated; today `/VE` is ignored and `/P` only for a group's own membership.
- **Automatic usage rules** (`/AS` of a configuration): the new `interp.Options.layer_event`
  (`view` by default, or `print`, `export`) says which event applies; a group whose usage says off
  for the event is off, unless the viewer set it.
- Depth, group count and expression size are bounded; hostile loops end.

## Testing

From the standard's tables and examples, built in the tests; damaged and hostile input for the XML
reader (entities, deep nesting, huge attributes, truncation), every allocation failing, safeguards
removed in turn; the three against Poppler (`pdfinfo`'s metadata and `pdftoppm` with layers) where it
reads them; real files for counts only.

## Alternatives

| Option | For | Against |
|---|---|---|
| **Read XMP as a few properties and raw bytes** (proposed) | small; the viewer can parse the rest | a viewer wanting all of XMP parses it again |
| A full RDF/XMP model | everything is available | large, much of it unused, and a bigger hostile surface |
| Layer state saved into the file | a viewer need not remember | writing optional content is an edit with its own design; not asked for |

## As built

### Step A: XMP

`src/xmp.zig` and `src/xmp_tests.zig` as designed. Limits: depth 64, 200 000 elements, 64 attributes per element, 256 declarations, 256 list items, 64 KiB per value, 256 KiB of values in all, 1 MiB of packet. A `<!DOCTYPE` ends the reading, so no entity is ever defined by the file. UTF-16 packets give only `raw`.

Checks: 781+ tests (hostile packets, truncation, fuzz, every allocation failing); 34 of the 400 system PDFs carry a packet, and `pdfmeta` agrees with an independent reading (Python's ElementTree over the packet from `pdfinfo -meta`) on all 34. The safeguard check (`test/tools/mutants-xmp.py`, 13 mutants) catches every one that can be seen. Two cannot be seen and are not claimed: the per-value cut in `characters` (`clean` cuts at the same size, so only memory use differs) and the declaration cap (only time differs).

### Step B: viewer requests

`src/viewer.zig` and `src/viewer_tests.zig` as designed, with these differences: `open` is a `link.Target` (a place, a URI, a named action, or the kind of action) rather than a new type, and a destination does not carry its zoom kind (`outline.Destination` has `x` and `y` only). `NumCopies` is kept when 1 to 5; `PrintPageRange` pairs outside the document are dropped, and at most 64 are read. `/FullScreen` and `/UseAttachments` are modes of `/PageMode` only, so `NonFullScreenPageMode` gives `use_none` for them.

The viewer test file covers defaults, every preference, values the standard does not name, each kind of opening action, a loop of destination dictionaries and every allocation failing. 400 system PDFs read without a problem: 398 ask for a single page, 240 for the outline, 233 open at page 1.

### Step C: layers

`src/layers.zig` and `src/layers_tests.zig`. `layers.list(a, doc)` returns `Layers { layers, order, radio_groups }`; `layers.offGroups` and `layers.hides` are the rules the renderer uses (`Renderer.loadOcgs` and `hidden` now call them, with the same results as before for the policies). Differences from the plan above: `setLayer` returns `Allocator.Error!bool`, false for a locked group or one that is not in `/OCGs`; a locked member of a radio set is left as it is when another is turned on. A visibility expression that cannot be read, or is deeper than 16 or larger than 1024 nodes, counts as visible. In an automatic rule one purpose saying off is enough to turn the group off. Groups are those listed in `/OCProperties /OCGs` as indirect objects; only the default configuration `/D` is read, not `/Configs`.

Not done: saving a configuration, `/Configs`, and checking a group's `/Intent` against the configuration's.

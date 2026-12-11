# 0026: Actions and JavaScript

Status: **accepted** by the maintainer, 2026-12-10 (steps A to F, with the object model copied from
pdf.js). The first design of stage 7's core set (`docs/ROADMAP.md`).

## Problem

pdf-zig reads three kinds of action (`GoTo`, `URI`, `Named`) and gives others their type name
only. It reports no additional actions (`AA`) and runs no script, so a form that calculates,
validates or formats its fields in JavaScript is filled without any of that.

QuickJS-ng is already chosen as the engine (2026-12-01).

## What was tried first

QuickJS-ng 0.18.0 was built from source with `zig cc` and given the form scripting of pdf.js
6.5.438 (`src/scripting_api`, unmodified), with a stand-in host of a few lines. A `Calculate`
action (`AFSimple_Calculate`, 2 + 3 on `40`) and a `Format` action (`AFNumber_Format`) gave the
value 43 and the text `$43.00`. The process peaked about 1 MiB above an empty script.

The scripting layer talks to its host in a small way: one call to start it with the fields as
data, one to hand it an event, and messages back saying which field changed and what the script
asks the viewer to do.

## Proposal

### A. Actions, read and reported (`action.zig`, in the core library)

- Every action type of table 198 and of PDF 2.0, as a tagged union with its parameters; an
  unknown type keeps its name.
- `Next` chains, flattened in order, with bounds and loop detection.
- Where actions sit: the catalog (`OpenAction`, `AA`, the `Names` tree of document scripts),
  pages, annotations and fields (`AA`, `A`), and bookmarks.
- Script text is decoded to UTF-8 from a string or a stream.
- Nothing is run or followed. `link.Target` stays as it is.

### B. The engine (`pdf_js`, optional, `-Djs=true`)

- QuickJS-ng 0.18.0 as a lazy dependency, four C files (`quickjs.c`, `libregexp.c`,
  `libunicode.c`, `dtoa.c`), built by our `build.zig`. **Not** `quickjs-libc.c`, so scripts have
  no files, processes or network.
- The engine allocates through the caller's allocator, under a memory limit (64 MiB by
  default), a stack limit and a time budget for each event (the interrupt handler). A script
  that passes one ends with an error, and the session can go on or be dropped.
- One function leads out of the engine, the one the scripting layer calls its host with.

### C. The object model: pdf.js's scripting

- Its 15 files and two shared ones, about 140 KB of JavaScript under Apache-2.0, **copied into
  `src/js/pdfjs/`**, unmodified, with their licence and the release they came from. A script
  in `test/tools/` checks them against that release. The whole pdf.js source is a 134 MB
  download, too much to fetch at build time for these.
- As with `pdf_openssl`, a program that includes `pdf_js` distributes the whole under version 3
  of the licence. The core library is unchanged.

### D. The session, and what comes out of it

- `Session.open` takes a document, gives the scripting layer the fields and document scripts,
  and runs the opening events.
- The caller sends what the user does: keystroke, commit, focus, blur, mouse, page open and
  close, and "before save" and "before print".
- Each call returns **changes** (a field's value, its formatted text, hidden, read only,
  colours) and **requests** (open a URL, print, save, submit, zoom, go to a page, beep, a
  timer). **The library performs no request;** the viewer decides.
- `alert`, `confirm` and `prompt` are callbacks the caller may give. Without them an alert is
  recorded, `confirm` is false and `prompt` is cancelled.
- Timers are requests; the caller says when one fires.

### E. Writing the results (`form.zig`)

`apply` puts the changes into an `Update`: the value in `V`, and the formatted text only in
the appearance (as `Format` is meant to work, 12.6.3). This needs a way to give `setText` a
shown text that differs from the value.

### F. An example, and checks

`pdffill` gains `-js`. Tests are taken from the standard and from small scripts written here;
results of calculations and formats are compared with MuPDF's, if its JavaScript can be driven
from `mutool` here (not yet tried). Fuzzing covers action reading and the messages that come
back from the engine. Each step gets a safeguard check.

## What this does not protect against

The limits stop a script from using unbounded memory or time. They are **not** an operating
system sandbox: QuickJS-ng is C code running in the caller's process on hostile input, and a
memory error in it is a memory error in the caller. A viewer that wants more has to run it in
a separate process. Scripts also see the real date and whatever language and platform names the
caller passes. None of this has had an outside review.

## Alternatives

- **Our own object model** in place of pdf.js's: smaller if limited to the `AF…` functions and
  simple field access, MIT or LGPL-2.1 throughout, but most of the work of this design, and
  further from what files expect.
- **Only the common `AF…` forms, read as data and computed in Zig,** with no engine: covers
  many forms and no others, and the engine was chosen.
- **Fetching pdf.js** as a dependency, or its `pdfjs-dist` package, whose scripting is only
  there minified.

## As built

### Step A: actions

`action.Reader`: `catalogActions`, `documentScripts`, `pageActions`, `actionsOf` (a dictionary)
and `actionsOfObject`, with `chain` underneath. `link.list` is unchanged.

- A chain is at most 256 actions, each before what its `Next` leads to; an action that leads
  back to one above it ends there, and one shared by two branches is given in both. A reader
  gives at most 100,000 actions and decodes 16 MiB of script; a stream shared by many fields is
  decoded once.
- `AA` is inherited through `Parent`, the nearest dictionary giving each trigger. `A` is not.
- `GoToE`'s target dictionary, `Launch`'s platform dictionaries and a `Movie` action's other
  entries are not read. `GoToDp` and `RichMediaExecute` give their name only.
- `pdfinfo FILE -a` prints what a file holds.
- **Checked against Poppler's `pdfinfo -js`** on the 1,139 test files of pdf.js 6.5.438 and its
  XFA links: Poppler 26.01 finds scripts in 115, and `pdfinfo -a` here has every one of them in
  114. The other, a fuzzed file, pdf-zig refuses for its encryption. No file crashed it.

### Step B: the engine

`src/js/`: `shim.c` holds every `JSValue`; `engine.zig` passes strings. QuickJS-ng 0.18.0 is a
lazy dependency. Defaults: 64 MiB, 512 KiB of stack, 2 s for each call. `-fno-sanitize=undefined`
is given to the C files so that every build mode behaves alike. It links libc.

- **The time limit is weaker than proposed above.** The engine asks whether to stop while
  script code and regular expressions run, **not inside built-in functions**. Measured with
  `qjs` of the same release: `includes` and `reverse` on an array of length 4,294,967,295 ran
  past 20 s in under 4 MB; `indexOf` and `join` over 300,000,000 took 6 s and 4 s. So a hostile
  script can hang the call. Closing this would take a patched engine or running scripts where
  they can be abandoned; for now the caller must do the second if it cannot afford a hang.

### Step C: pdf.js's scripting

`src/js/pdfjs/` holds the 15 files of `scripting_api/`, two of `shared/` and the licence, of
pdf.js 6.5.438, checked by `test/tools/pdfjs-check.py`. `sandbox.load` gives an engine these as
modules and the document's data. **The data is passed through `JSON.parse`,** since a field may
be named `__proto__`, which an object literal would not keep. The scripting layer takes
`callExternalFunction` for itself, so a document's script cannot call the host directly.

### Allocation failure (found 2026-12-10)

**QuickJS-ng 0.18.0 can crash the process when an allocation fails** while it compiles a
script, whether memory has run out or the memory limit refuses. Failing each allocation in turn
found three places within the first sweep: two in `resolve_labels` (an unchecked buffer; the
same code is on its `master`), which `src/js/patch.zig` fixes at build, and one in the parser
(a failed `push_scope` is ignored and `pop_scope` then reads past the scopes), which is not
fixed. The sweep was stopped there: there are likely more. No script of ours reached a crash
through the memory limit alone, which does not show that none can.

The release tests of 0.14.0 met the parser crash in a ReleaseSafe build, in the test that fails
allocations through a whole session. That test is now run in Debug builds only; its passing
there is not evidence that the engine is safe.

Until this is settled, **the memory limit is not a safe limit,** and a program that runs scripts
of untrusted files in its own process can be crashed by one.

### Step D: the session

`session.Session` (`create`, `open`, `dispatch`, `destroy`). `create` reads fields, scripts and
document information and does not keep the document. Widgets are named by object number.

- **Events:** keystroke, commit, a field's click, focus, blur and mouse, page open and close,
  save, print, close, a reset the caller made, a timer.
- **A change** gives a widget, its siblings, and what was set: value, formatted text, selection,
  focus, hidden, read only, required, display; and the whole message as JSON.
- **Requests:** alert, print, page, zoom, layout, console line, script error, timer.
- **What pdf.js limits:** one dialog, print, page jump or zoom for each thing the user does.
  Its scripting layer opens no URL and submits no form, so no request for either exists.
- **Not given to scripts:** the file's name, path or size, and the user's name.
- A reader of the data stops at 32 MiB (`TooLarge`), and one call gives at most 4 MiB of
  changes and requests (`truncated`).

### Step E: writing the results

`pdf_js.apply` rather than a function of `form.zig`, since the changes are the module's; the core
gained `form.setTextShown`, which stores one text and draws another. `apply` writes fields marked
read only, writes value, display, hidden, read only and required, and **not** colours or list
items a script changed. It counts the values it could not write.

### Step F: the example and the checks

`pdffill IN OUT --js name=value…` (built with `-Djs=true`) types each value as a viewer would,
saves what the scripts change, and prints what they ask.

**Compared with MuPDF 1.27** (`mutool run`, JavaScript enabled) on a made-up form of 15 fields,
with Poppler reading the page text:

- Calculations could **not** be compared: in this MuPDF every script that reads another field
  fails (`getField` gives null; the cause was not looked into). Ours (sum, product, average,
  minimum, maximum, a custom script) match arithmetic done by hand.
- ZIP, phone and `printx` formats agree.
- `AFTime_Format(1)` on a stored `14:05` shows `2:05 pm` in MuPDF and **`12:14 pm` here**: the
  value does not fit the format `h:MM tt` and pdf.js guesses at it.
- `AFDate_FormatEx` on a stored `2026-03-09` shows **`8 Mar 2026`** west of Greenwich, since an
  ISO date is read as UTC; MuPDF showed nothing.

Both are pdf.js's behaviour, kept since its files are unmodified.

## Amendment: a worker process (accepted 2026-12-10)

The maintainer chose to run scripts **in a separate process**, because of the crashes and the
loops that the time limit does not reach.

- `Session` takes `isolation`, with no default: `.worker` with the command that starts the
  worker, or `.in_process`, which keeps the risks above.
- The worker holds only the engine. The document is read in the caller's process, which sends
  the worker the fields and scripts as data, then events, and answers what the scripts ask. The
  messages from the worker are treated as hostile and are bounded.
- The caller **kills** a worker that passes the time limit; a worker that dies ends the session
  with an error and nothing else. The worker also arms its own alarm, so one left behind does
  not run on.
- `pdf_js.worker.run` is the worker's whole program, so an application can be its own worker.
- This contains crashes and hangs. It is **not** protection against code that takes the worker
  over: the worker runs with the user's rights. Confining it further (a system call filter) is
  not done.

### As built: the worker

`src/js/worker.zig` holds both ends. Messages are a tag, a length and bytes over a socket pair;
the parent bounds each one and every wait. The deadline of a call is the engine's time limit and
2 s more (loading: 5 s and three limits), not counting time in the caller's dialog functions;
the engine's own clock stops for them too, which it did not before. Past the deadline the worker
is killed with `SIGKILL`. It runs with core files off. `pdffill --js` is its own worker.

Tests drive the real worker, including a loop the engine cannot stop (`Array.reverse` on a very
long array), and stand-in workers (`/bin/sh`) that exit, crash, hang or send nonsense. No test
makes the real worker crash. Linux and the BSDs only; elsewhere starting a worker fails.

A fault found on the way: a session's strings could point into memory the engine had freed when
a host call returned. Fixed, with a test.

### As built: the randomized tests

Fixed seeds, in the ordinary tests: damaged files through the action reader and the readers of
0027 (`src/hostile_tests.zig`), random host calls into a session (`session.zig`) and random
messages from a stand-in worker (`worker_tests.zig`). They are not coverage-guided and run a
fixed number of cases.

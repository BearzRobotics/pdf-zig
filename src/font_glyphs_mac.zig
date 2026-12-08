// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The 258 glyph names of the Macintosh standard order, which the `post` table of a TrueType font
//! refers to by index 0 to 257 (the OpenType specification, `post`). The names after index 257 are
//! the font's own.

pub const names = [258][]const u8{
    ".notdef",      ".null",         "nonmarkingreturn", "space",          "exclam",           "quotedbl",      "numbersign",    "dollar",
    "percent",      "ampersand",     "quotesingle",      "parenleft",      "parenright",       "asterisk",      "plus",          "comma",
    "hyphen",       "period",        "slash",            "zero",           "one",              "two",           "three",         "four",
    "five",         "six",           "seven",            "eight",          "nine",             "colon",         "semicolon",     "less",
    "equal",        "greater",       "question",         "at",             "A",                "B",             "C",             "D",
    "E",            "F",             "G",                "H",              "I",                "J",             "K",             "L",
    "M",            "N",             "O",                "P",              "Q",                "R",             "S",             "T",
    "U",            "V",             "W",                "X",              "Y",                "Z",             "bracketleft",   "backslash",
    "bracketright", "asciicircum",   "underscore",       "grave",          "a",                "b",             "c",             "d",
    "e",            "f",             "g",                "h",              "i",                "j",             "k",             "l",
    "m",            "n",             "o",                "p",              "q",                "r",             "s",             "t",
    "u",            "v",             "w",                "x",              "y",                "z",             "braceleft",     "bar",
    "braceright",   "asciitilde",    "Adieresis",        "Aring",          "Ccedilla",         "Eacute",        "Ntilde",        "Odieresis",
    "Udieresis",    "aacute",        "agrave",           "acircumflex",    "adieresis",        "atilde",        "aring",         "ccedilla",
    "eacute",       "egrave",        "ecircumflex",      "edieresis",      "iacute",           "igrave",        "icircumflex",   "idieresis",
    "ntilde",       "oacute",        "ograve",           "ocircumflex",    "odieresis",        "otilde",        "uacute",        "ugrave",
    "ucircumflex",  "udieresis",     "dagger",           "degree",         "cent",             "sterling",      "section",       "bullet",
    "paragraph",    "germandbls",    "registered",       "copyright",      "trademark",        "acute",         "dieresis",      "notequal",
    "AE",           "Oslash",        "infinity",         "plusminus",      "lessequal",        "greaterequal",  "yen",           "mu",
    "partialdiff",  "summation",     "product",          "pi",             "integral",         "ordfeminine",   "ordmasculine",  "Omega",
    "ae",           "oslash",        "questiondown",     "exclamdown",     "logicalnot",       "radical",       "florin",        "approxequal",
    "Delta",        "guillemotleft", "guillemotright",   "ellipsis",       "nonbreakingspace", "Agrave",        "Atilde",        "Otilde",
    "OE",           "oe",            "endash",           "emdash",         "quotedblleft",     "quotedblright", "quoteleft",     "quoteright",
    "divide",       "lozenge",       "ydieresis",        "Ydieresis",      "fraction",         "currency",      "guilsinglleft", "guilsinglright",
    "fi",           "fl",            "daggerdbl",        "periodcentered", "quotesinglbase",   "quotedblbase",  "perthousand",   "Acircumflex",
    "Ecircumflex",  "Aacute",        "Edieresis",        "Egrave",         "Iacute",           "Icircumflex",   "Idieresis",     "Igrave",
    "Oacute",       "Ocircumflex",   "apple",            "Ograve",         "Uacute",           "Ucircumflex",   "Ugrave",        "dotlessi",
    "circumflex",   "tilde",         "macron",           "breve",          "dotaccent",        "ring",          "cedilla",       "hungarumlaut",
    "ogonek",       "caron",         "Lslash",           "lslash",         "Scaron",           "scaron",        "Zcaron",        "zcaron",
    "brokenbar",    "Eth",           "eth",              "Yacute",         "yacute",           "Thorn",         "thorn",         "minus",
    "multiply",     "onesuperior",   "twosuperior",      "threesuperior",  "onehalf",          "onequarter",    "threequarters", "franc",
    "Gbreve",       "gbreve",        "Idotaccent",       "Scedilla",       "scedilla",         "Cacute",        "cacute",        "Ccaron",
    "ccaron",       "dcroat",
};

const std = @import("std");

test "the Macintosh standard names: the ends, the ASCII run and a few between" {
    try std.testing.expectEqual(@as(usize, 258), names.len);
    try std.testing.expectEqualStrings(".notdef", names[0]);
    try std.testing.expectEqualStrings("space", names[3]);
    try std.testing.expectEqualStrings("A", names[36]);
    try std.testing.expectEqualStrings("a", names[68]);
    try std.testing.expectEqualStrings("asciitilde", names[97]);
    try std.testing.expectEqualStrings("Adieresis", names[98]);
    try std.testing.expectEqualStrings("fi", names[192]);
    try std.testing.expectEqualStrings("dcroat", names[257]);
}

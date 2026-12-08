// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The names that `pdf_cjk` holds.

/// ISO 32000-1 table 118 (and not Identity-H and -V, which need no data).
pub const table118 = [_][]const u8{
    // Chinese (Simplified)
    "GB-EUC-H",      "GB-EUC-V",      "GBpc-EUC-H",       "GBpc-EUC-V",       "GBK-EUC-H",      "GBK-EUC-V",
    "GBKp-EUC-H",    "GBKp-EUC-V",    "GBK2K-H",          "GBK2K-V",          "UniGB-UCS2-H",   "UniGB-UCS2-V",
    "UniGB-UTF16-H", "UniGB-UTF16-V",
    // Chinese (Traditional)
    "B5pc-H",           "B5pc-V",           "HKscs-B5-H",     "HKscs-B5-V",
    "ETen-B5-H",     "ETen-B5-V",     "ETenms-B5-H",      "ETenms-B5-V",      "CNS-EUC-H",      "CNS-EUC-V",
    "UniCNS-UCS2-H", "UniCNS-UCS2-V", "UniCNS-UTF16-H",   "UniCNS-UTF16-V",
    // Japanese
      "83pv-RKSJ-H",    "90ms-RKSJ-H",
    "90ms-RKSJ-V",   "90msp-RKSJ-H",  "90msp-RKSJ-V",     "90pv-RKSJ-H",      "Add-RKSJ-H",     "Add-RKSJ-V",
    "EUC-H",         "EUC-V",         "Ext-RKSJ-H",       "Ext-RKSJ-V",       "H",              "V",
    "UniJIS-UCS2-H", "UniJIS-UCS2-V", "UniJIS-UCS2-HW-H", "UniJIS-UCS2-HW-V", "UniJIS-UTF16-H", "UniJIS-UTF16-V",
    // Korean
    "KSC-EUC-H",     "KSC-EUC-V",     "KSCms-UHC-H",      "KSCms-UHC-V",      "KSCms-UHC-HW-H", "KSCms-UHC-HW-V",
    "KSCpc-EUC-H",   "UniKS-UCS2-H",  "UniKS-UCS2-V",     "UniKS-UTF16-H",    "UniKS-UTF16-V",
};

## Copyright (c) 2026 nimbase (MIT, see LICENSE at repo root).
## Portions derived from excelize (https://github.com/qax-os/excelize,
## commit 0434413, 2026-09-18): Copyright (c) 2016-2026 The excelize
## Authors, Copyright (c) 2011-2017 Geoffrey J. Teale, BSD-3-Clause.
## SPDX-License-Identifier: MIT AND BSD-3-Clause
##
## Shared string table: lazy load of `xl/sharedStrings.xml`.
## Ports of excelize `sharedStringsReader` and `xlsxSI.String()`.

proc siText(si: XmlNode): string =
  ## Plain text of one `si` in document order: direct `t` children
  ## and every rich-run `r/t` as encountered. (Phonetic `rPh` runs are
  ## pronunciation hints, not cell text.)
  if si == nil or si.kind != xnElement: return ""
  for child in si.children:
    if child.kind != xnElement: continue
    case localName(child.tag)
    of "t":
      result.add childText(child)
    of "r":
      for t in childElemsL(child, "t"):
        result.add childText(t)
    else:
      discard

proc sharedStrings*(f: XlsxFile): seq[string] =
  ## All shared strings in index order, loaded once. A missing
  ## `xl/sharedStrings.xml` yields an empty table (not an error).
  if f.sstLoaded: return f.sharedStrings
  f.sstLoaded = true
  let root = readXmlPart(f, "xl/sharedStrings.xml")
  if root == nil: return f.sharedStrings
  if localName(root.tag) != "sst":
    raise newException(XlsxError,
      "xl/sharedStrings.xml root is <" & root.tag & ">, want <sst>")
  for si in childElemsL(root, "si"):
    f.sharedStrings.add siText(si)
    f.sstNodes.add si
  f.sharedStrings

proc sharedString*(f: XlsxFile, idx: int): string =
  ## String by index. Raises XlsxError when out of range (excelize
  ## `ErrInvalidSharedStringIndex` parity).
  let sst = sharedStrings(f)
  if idx < 0 or idx >= sst.len:
    raise newException(XlsxError,
      "shared string index out of range: " & $idx)
  sst[idx]

## XLSX writer tests (W1 fresh build).
##
## Hermetic: build in memory, reopen through the reader, compare values.
## No external tools (no excelize, no LibreOffice in CI). Zip timestamps
## are non-deterministic by design (`opendocs/zip` stamps `now()`), so
## tests round-trip through the reader, never byte-compare.

import std/[unittest, tables, strutils, os, tempfiles, times]
import openparser/colors
import opendocs/xlsx
import opendocs/zip

suite "xlsx writer fresh build":
  test "all five cell types round-trip":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "hello")
    doc.setCellNum("Sheet1", "B1", 1.5)
    doc.setCellInt("Sheet1", "C1", 42)
    doc.setCellBool("Sheet1", "D1", true)
    doc.setCellBool("Sheet1", "D2", false)
    doc.setCellDate("Sheet1", "E1", dateTime(2026, mJan, 2, 12, 0, 0, 0, utc()))
    doc.setCellFormula("Sheet1", "F1", "SUM(A1:B1)")
    doc.setCellFormulaValue("Sheet1", "F2", "A1+1", 43.5)
    doc.setCellFormulaStr("Sheet1", "F3", "CONCAT(A1)", "hello!")
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getCellValue("Sheet1", "A1") == "hello"
    check f.getCellType("Sheet1", "A1") == ctySharedString
    check f.getCellValue("Sheet1", "B1") == "1.5"
    check f.getCellValue("Sheet1", "C1") == "42"
    # Unstyled bools read back raw ("1"/"0"): TRUE/FALSE text is a
    # formatted view that needs a bool number format (W3 styles).
    check f.getCellValue("Sheet1", "D1") == "1"
    check f.getCellValue("Sheet1", "D2") == "0"
    check f.getCellType("Sheet1", "D1") == ctyBool
    let serial = f.getCellValue("Sheet1", "E1")
    check serial.parseFloat() > 40000.0
    check f.getCellFormula("Sheet1", "F1") == "SUM(A1:B1)"
    check f.getCellValue("Sheet1", "F1") == ""
    check f.getCellFormula("Sheet1", "F2") == "A1+1"
    check f.getCellValue("Sheet1", "F2") == "43.5"
    check f.getCellFormula("Sheet1", "F3") == "CONCAT(A1)"
    check f.getCellValue("Sheet1", "F3") == "hello!"

  test "second sheet and strings dedupe":
    var doc = newXlsxDoc()
    doc.addSheet("Second")
    doc.setCellStr("Sheet1", "A1", "dup")
    doc.setCellStr("Second", "A1", "dup")
    doc.setCellStr("Second", "B2", "other")
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getSheetList() == @["Sheet1", "Second"]
    check f.getCellValue("Second", "A1") == "dup"
    check f.getCellValue("Second", "B2") == "other"
    check f.getSheetDimension("Second") == "A1:B2"

  test "sheet name validation fails loudly":
    var doc = newXlsxDoc()
    expect XlsxError:
      doc.addSheet("")
    expect XlsxError:
      doc.addSheet("Sheet1") # case-insensitive duplicate
    expect XlsxError:
      doc.addSheet("sheet1")
    expect XlsxError:
      doc.addSheet("a/b")
    expect XlsxError:
      doc.addSheet("a:b")
    expect XlsxError:
      doc.addSheet("'quoted'")
    expect XlsxError:
      doc.addSheet("12345678901234567890123456789012") # 32 chars

  test "bad cell refs fail loudly":
    var doc = newXlsxDoc()
    expect XlsxError:
      doc.setCellStr("Sheet1", "ZZZ9", "x")
    expect XlsxError:
      doc.setCellStr("Nope", "A1", "x")
    expect XlsxError:
      doc.setCellNum("Sheet1", "A0", 1.0)
    expect XlsxError:
      doc.setCellFormula("Sheet1", "A1", "")
    expect XlsxError:
      doc.setCellFormula("Sheet1", "A1", "=SUM(A1)")

  test "long strings truncate at 32767 UTF-16 units":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", 'a'.repeat(40000))
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getCellValue("Sheet1", "A1").len == 32767

  test "dates before the epoch fail loudly":
    var doc = newXlsxDoc()
    expect XlsxError:
      doc.setCellDate("Sheet1", "A1",
        dateTime(1890, mJan, 1, 0, 0, 0, 0, utc()))

  test "non-finite floats store as strings":
    var doc = newXlsxDoc()
    doc.setCellNum("Sheet1", "A1", Inf)
    doc.setCellNum("Sheet1", "A2", NegInf)
    doc.setCellNum("Sheet1", "A3", Nan)
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getCellType("Sheet1", "A1") == ctySharedString
    check "Inf" in f.getCellValue("Sheet1", "A1")

  test "spill path round-trips with a tiny threshold":
    var doc = newXlsxDoc()
    for i in 1 .. 200:
      doc.setCellStr("Sheet1", "A" & $i, "row value number " & $i)
      doc.setCellNum("Sheet1", "B" & $i, i.float)
    let opts = XlsxWriteOpts(spillThresholdBytes: 512,
      spillCapBytes: 64 * 1024 * 1024, spillDir: "")
    let img = doc.saveXlsxBytes(opts)
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getCellValue("Sheet1", "A1") == "row value number 1"
    check f.getCellValue("Sheet1", "B200") == "200"
    check f.getCellValue("Sheet1", "A200") == "row value number 200"

  test "spill cap exceeded fails loudly":
    var doc = newXlsxDoc()
    for i in 1 .. 50:
      doc.setCellStr("Sheet1", "A" & $i, "padding value " & $i)
    let opts = XlsxWriteOpts(spillThresholdBytes: 1,
      spillCapBytes: 10, spillDir: "")
    expect XlsxError:
      discard doc.saveXlsxBytes(opts)

  test "raw parts carry through byte-exact":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "hi")
    let blob = @[1'u8, 2, 3, 4, 5]
    doc.rawParts["xl/drawings/drawing1.xml"] = blob
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    check arch.readEntry("xl/drawings/drawing1.xml") == blob
    # Modeled parts win on collision; rels always regenerate.
    doc.rawParts["xl/workbook.xml"] = @[9'u8]
    doc.rawParts["_rels/.rels"] = @[9'u8]
    let img2 = doc.saveXlsxBytes()
    let arch2 = openZipBytes(img2)
    check arch2.readEntry("xl/workbook.xml") != @[9'u8]

  test "docProps round-trip":
    var doc = newXlsxDoc()
    doc.coreProps = XlsxDocProps(title: "T", creator: "me",
      language: "en-US", revision: "3")
    doc.appCompany = "nimbase"
    doc.customProps["Owner"] = "Alice"
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let p = f.getDocProps()
    check p.title == "T"
    check p.creator == "me"
    check p.revision == "3"
    let a = f.getAppProps()
    check "opendocs" in a["Application"]
    check a["SheetCount"] == "1"
    check f.getCustomProps()["Owner"] == "Alice"

  test "save to file and reopen":
    var doc = newXlsxDoc()
    doc.setCellInt("Sheet1", "A1", 7)
    let path = getTempDir() / "nimbase-xlsx-write-test.xlsx"
    try:
      doc.saveXlsx(path)
      let f = openXlsx(path)
      defer: f.closeXlsx()
      check f.getCellValue("Sheet1", "A1") == "7"
    finally:
      try: removeFile(path)
      except OSError: discard

suite "xlsx writer styles":
  test "date style renders serials as dates":
    var doc = newXlsxDoc()
    doc.setCellDate("Sheet1", "A1",
      dateTime(2026, mJan, 2, 12, 0, 0, 0, utc()))
    let di = doc.addStyle(XlsxCellStyle(numFmtCode: "mm-dd-yy"))
    check di == 1 # first appended xf (0 stays reserved for unstyled)
    doc.setCellStyle("Sheet1", "A1", di)
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getCellValue("Sheet1", "A1") == "01-02-26"
    check f.getCellStyle("Sheet1", "A1").numFmtId == 14
    check f.formatApplied("Sheet1", "A1")

  test "bool style renders TRUE/FALSE":
    var doc = newXlsxDoc()
    doc.setCellBool("Sheet1", "A1", true)
    doc.setCellBool("Sheet1", "A2", false)
    let bi = doc.addStyle(XlsxCellStyle()) # empty style: nonzero index
    check bi == 1
    doc.setRangeStyle("Sheet1", "A1", "A2", bi)
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getCellValue("Sheet1", "A1") == "TRUE"
    check f.getCellValue("Sheet1", "A2") == "FALSE"

  test "custom number format allocates ids from 164":
    var doc = newXlsxDoc()
    doc.setCellNum("Sheet1", "A1", 1.5)
    let ci = doc.addStyle(XlsxCellStyle(numFmtCode: "0.000"))
    doc.setCellStyle("Sheet1", "A1", ci)
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getCellValue("Sheet1", "A1") == "1.500"
    let st = f.getCellStyle("Sheet1", "A1")
    check st.numFmtId >= 164
    check f.formatApplied("Sheet1", "A1")
    check not f.formatApplied("Sheet1", "A2") # absent cell, unstyled

  test "font fill border alignment round-trip":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "styled")
    let red = Color(r: 1.0, g: 0.0, b: 0.0, a: 1.0, format: cfHex,
      valid: true)
    let idx = doc.addStyle(XlsxCellStyle(
      hasFont: true,
      font: XlsxFont(name: "Arial", size: 14.0, bold: true, color: red),
      hasFill: true,
      fill: XlsxFill(kind: "pattern", pattern: "solid", fgColor: red),
      hasBorder: true,
      border: XlsxBorder(left: XlsxBorderSide(style: "thin", color: red)),
      hasAlignment: true,
      alignment: XlsxAlignment(horizontal: "center", wrapText: true)))
    doc.setCellStyle("Sheet1", "A1", idx)
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let st = f.getCellStyle("Sheet1", "A1")
    check st.hasFont
    check st.font.name == "Arial"
    check st.font.size == 14.0
    check st.font.bold
    check st.font.color.valid
    check st.hasFill
    check st.fill.pattern == "solid"
    check st.hasBorder
    check st.border.left.style == "thin"
    check st.hasAlignment
    check st.alignment.horizontal == "center"
    check st.alignment.wrapText
    # Theme part ships so colors resolve (reader needs it).
    let arch = openZipBytes(img)
    check arch.findEntry("xl/theme/theme1.xml") >= 0

  test "identical styles dedupe, empty never aliases 0":
    var doc = newXlsxDoc()
    let a = doc.addStyle(XlsxCellStyle(numFmtCode: "0.00"))
    let b = doc.addStyle(XlsxCellStyle(numFmtCode: "0.00"))
    check a == b
    check a == 1
    let c = doc.addStyle(XlsxCellStyle())
    let d = doc.addStyle(XlsxCellStyle())
    check c == d
    check c != 0
    check c != a # different content (no numFmt), different index

  test "style errors fail loudly":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "x")
    expect XlsxError:
      doc.setCellStyle("Sheet1", "A1", 7) # out of range
    expect XlsxError:
      doc.setCellStyle("Sheet1", "B9", 0) # absent cell
    expect XlsxError:
      doc.setRangeStyle("Sheet1", "A1", "A2", 0) # A2 absent
    expect XlsxError:
      discard doc.addStyle(XlsxCellStyle(hasFill: true,
        fill: XlsxFill(kind: "gradient")))
    expect XlsxError:
      doc.setRangeStyle("Sheet1", "ZZZ1", "A2", 0)

func strToBytes(s: string): seq[byte] =
  ## Test-only string -> bytes (no archive dependency).
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

func bytesToStr(b: seq[byte]): string =
  ## Test-only bytes -> string for zip entry substring checks.
  result = newString(b.len)
  if b.len > 0:
    copyMem(addr result[0], unsafeAddr b[0], b.len)

func makePng(w, h: int): seq[byte] =
  ## Minimal PNG signature + IHDR header (sniffer reads dims only).
  result = @[0x89'u8, 'P'.byte, 'N'.byte, 'G'.byte, 0x0D'u8, 0x0A'u8,
    0x1A'u8, 0x0A'u8, 0'u8, 0'u8, 0'u8, 13'u8,
    'I'.byte, 'H'.byte, 'D'.byte, 'R'.byte]
  for shift in [24, 16, 8, 0]:
    result.add byte((w shr shift) and 0xFF)
  for shift in [24, 16, 8, 0]:
    result.add byte((h shr shift) and 0xFF)
  for _ in 0 ..< 9:
    result.add 0'u8

suite "xlsx writer open-edit":
  test "edit a built file, untouched data survives":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "keep")
    doc.setCellNum("Sheet1", "B2", 3.25)
    doc.addMerge("Sheet1", "C1:D2")
    doc.addDefinedName("MyName", "Sheet1!$A$1")
    let di = doc.addStyle(XlsxCellStyle(numFmtCode: "0.00"))
    doc.setCellNum("Sheet1", "C3", 1.0)
    doc.setCellStyle("Sheet1", "C3", di)
    doc.customProps["K"] = "V"
    var ed = openXlsxForEditBytes(doc.saveXlsxBytes())
    ed.setCellStr("Sheet1", "A1", "changed")
    ed.setCellInt("Sheet1", "E5", 9)
    let img = ed.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getCellValue("Sheet1", "A1") == "changed"
    check f.getCellValue("Sheet1", "B2") == "3.25"
    check f.isMerged("Sheet1", "C2")
    check f.getCellValue("Sheet1", "E5") == "9"
    check f.getDefinedNames().len == 1
    check f.getCustomProps()["K"] == "V"
    check f.getCellStyle("Sheet1", "C3").numFmtId == 2
    check f.getCellValue("Sheet1", "C3") == "1.00"

  test "edit a LibreOffice file, props and theme survive":
    var doc = openXlsxForEdit("tests/fixtures/xlsx/fixture1.xlsx")
    check doc.sheets.len == 2
    check doc.sheets[0].name == "Fruit"
    check doc.sheets[1].name == "Second"
    doc.setCellStr("Fruit", "A1", "edited")
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getCellValue("Fruit", "A1") == "edited"
    check f.getDocProps().language == "en-US" # core props carried
    let arch0 = openZipBytes(strToBytes(
      readFile("tests/fixtures/xlsx/fixture1.xlsx")))
    let arch1 = openZipBytes(img)
    check arch1.readEntry("xl/theme/theme1.xml") ==
      arch0.readEntry("xl/theme/theme1.xml") # theme byte-exact

  test "error cells and shared formulas survive":
    var doc = newXlsxDoc()
    doc.setCellError("Sheet1", "A1", "#DIV/0!")
    doc.setCellFormulaValue("Sheet1", "A2", "1/0", 0.0)
    var ed = openXlsxForEditBytes(doc.saveXlsxBytes())
    let img = ed.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getCellType("Sheet1", "A1") == ctyError
    check f.getCellValue("Sheet1", "A1") == "#DIV/0!"
    # Real shared formulas flatten to plain formulas with same values.
    var ed2 = openXlsxForEdit("tests/fixtures/xlsx/shared_formula.xlsx")
    let img2 = ed2.saveXlsxBytes()
    let g = openXlsxBytes(img2)
    defer: g.closeXlsx()
    let h = openXlsx("tests/fixtures/xlsx/shared_formula.xlsx")
    defer: h.closeXlsx()
    for cell in ["C1", "C2", "C3", "B2", "D2", "D5", "D6", "E7", "E8",
        "G9"]:
      check g.getCellFormula("Shared", cell) ==
        h.getCellFormula("Shared", cell)

  test "calcChain dropped, unknown parts carried":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "x")
    doc.rawParts["xl/calcChain.xml"] = @[1'u8, 2, 3]
    doc.rawParts["xl/drawings/drawing1.xml"] = @[9'u8, 9]
    var ed = openXlsxForEditBytes(doc.saveXlsxBytes())
    let img = ed.saveXlsxBytes()
    let arch = openZipBytes(img)
    check arch.findEntry("xl/calcChain.xml") < 0
    check arch.readEntry("xl/drawings/drawing1.xml") == @[9'u8, 9]

  test "chartsheets fail loudly instead of losing sheets":
    var w = newZipWriter()
    w.addFile("_rels/.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>""")
    w.addFile("xl/workbook.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheets><sheet name="Chart1" sheetId="1" r:id="rId1"/></sheets></workbook>""")
    w.addFile("xl/_rels/workbook.xml.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/chartsheet" Target="chartsheets/sheet1.xml"/></Relationships>""")
    expect XlsxError:
      discard openXlsxForEditBytes(w.toBytes())

  test "open-edit validation errors fail loudly":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "x")
    let idx = doc.addStyle(XlsxCellStyle(numFmtCode: "0.00"))
    expect XlsxError:
      doc.setCellStyle("Sheet1", "Missing", idx) # absent cell
    expect XlsxError:
      doc.setCellStyle("Nope", "A1", idx) # absent sheet
    expect XlsxError:
      doc.setCellStyle("Sheet1", "A1", 99) # bad index

suite "xlsx writer W3+ P0 fidelity":
  test "gradient fill survives open-edit save":
    var doc = openXlsxForEdit("tests/fixtures/xlsx/styles_full.xlsx")
    check doc.styleFills[3].kind == "gradient"
    let img = doc.saveXlsxBytes() # used to raise in writeStyleFill
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let fl = f.getStyle(2).fill
    check fl.kind == "gradient"
    check fl.gradientDegree == 90.0
    check fl.gradientColors.len == 2
    let c0 = fl.gradientColors[0].toRgb()
    check (c0.r, c0.g, c0.b) == (255, 0, 0)
    let c1 = fl.gradientColors[1].toRgb()
    check (c1.r, c1.g, c1.b) == (0, 0, 255)
    check fl.shading == 0
    let arch = openZipBytes(img)
    check "gradientFill" in bytesToStr(arch.readEntry("xl/styles.xml"))

  test "unmatched gradient fill fails loudly at open-edit":
    var w = newZipWriter()
    w.addFile("_rels/.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>""")
    w.addFile("xl/workbook.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Sheet1" sheetId="1" r:id="rId1"/></sheets></workbook>""")
    w.addFile("xl/_rels/workbook.xml.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>""")
    w.addFile("xl/worksheets/sheet1.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1"><v>1</v></c></row></sheetData></worksheet>""")
    w.addFile("xl/styles.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><fonts count="1"><font><sz val="11"/><name val="Calibri"/></font></fonts><fills count="3"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill><fill><gradientFill degree="33"><stop position="0"><color rgb="FFFF0000"/></stop><stop position="1"><color rgb="FF0000FF"/></stop></gradientFill></fill></fills><borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs><cellXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/></cellXfs></styleSheet>""")
    expect XlsxError:
      discard openXlsxForEditBytes(w.toBytes())

  test "named styles survive open-edit (fixture1)":
    var doc = openXlsxForEdit("tests/fixtures/xlsx/fixture1.xlsx")
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.styles.cellStyleXfs.len == 20
    check f.styles.cellStyles.len == 6
    check f.styles.cellStyles[3].name == "Currency"
    check f.styles.cellStyles[5].name == "Percent"
    check f.styles.cellStyles[3].hasBuiltinId
    check f.styles.cellStyles[3].builtinId == 4
    let arch = openZipBytes(img)
    let styles = bytesToStr(arch.readEntry("xl/styles.xml"))
    check "<cellStyleXfs count=\"20\">" in styles
    check "<cellStyles count=\"6\">" in styles
    check "xfId=\"-1\"" notin styles

  test "border diagonal flags and protection survive open-edit":
    var doc = openXlsxForEdit("tests/fixtures/xlsx/styles_full.xlsx")
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let b = f.getStyle(3).border
    check b.diagonalUp and b.diagonalDown
    check b.diagonal.style == "thin"
    let st = f.getStyle(1)
    check st.hasProtection
    check st.protection.locked
    check not st.protection.hidden

  test "explicit unlocked protection emits locked=0":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "x")
    let idx = doc.addStyle(XlsxCellStyle(hasProtection: true,
      protection: XlsxProtection(locked: false, hidden: true)))
    doc.setCellStyle("Sheet1", "A1", idx)
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    check "locked=\"0\"" in bytesToStr(arch.readEntry("xl/styles.xml"))
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let st = f.getCellStyle("Sheet1", "A1")
    check st.hasProtection
    check not st.protection.locked
    check st.protection.hidden

  test "column outline attrs survive open-edit":
    var doc = openXlsxForEdit("tests/fixtures/xlsx/cols.xlsx")
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    # sheet1.xml in the source is Geometry (sheetId 4 -> sheet4.xml out).
    var sheetXml = ""
    for name in ["xl/worksheets/sheet4.xml", "xl/worksheets/sheet1.xml"]:
      if arch.findEntry(name) >= 0:
        sheetXml = bytesToStr(arch.readEntry(name))
        break
    check "outlineLevel=\"1\"" in sheetXml
    check "collapsed=\"1\"" in sheetXml

  test "numFmt allocation stays above open-edit source ids":
    # Builtin-duplicate custom code (styles_full 164 -> "0.00") remaps
    # to the builtin id instead of claiming a custom slot.
    var doc = openXlsxForEdit("tests/fixtures/xlsx/styles_full.xlsx")
    check not doc.styleNumFmtIds.hasKey("0.00")
    let f0 = openXlsxBytes(doc.saveXlsxBytes())
    defer: f0.closeXlsx()
    check f0.getStyle(1).numFmtId == 2
    f0.closeXlsx()
    # Claimed custom ids survive hydration; the next allocation goes
    # above the max claimed id rather than to 164 + count.
    var built = newXlsxDoc()
    built.setCellNum("Sheet1", "A1", 1.5)
    let i1 = built.addStyle(XlsxCellStyle(numFmtCode: "0.000"))
    let i2 = built.addStyle(XlsxCellStyle(numFmtCode: "0.0000"))
    built.setCellStyle("Sheet1", "A1", i1)
    discard i2
    var ed = openXlsxForEditBytes(built.saveXlsxBytes())
    check ed.styleNumFmtIds["0.000"] == 164
    check ed.styleNumFmtIds["0.0000"] == 165
    ed.setCellNum("Sheet1", "B1", 2.5)
    let i3 = ed.addStyle(XlsxCellStyle(numFmtCode: "0.00000"))
    check ed.styleNumFmtIds["0.00000"] == 166
    ed.setCellStyle("Sheet1", "B1", i3)
    let f = openXlsxBytes(ed.saveXlsxBytes())
    defer: f.closeXlsx()
    check f.getCellStyle("Sheet1", "B1").numFmtId == 166
    check f.getCellValue("Sheet1", "B1") == "2.50000"
    check f.getCellValue("Sheet1", "A1") == "1.500"

  test "formula cached bool/error kinds survive open-edit":
    var doc = newXlsxDoc()
    doc.setCellFormulaError("Sheet1", "A1", "1/0", "#DIV/0!")
    doc.setCellFormulaBool("Sheet1", "A2", "TRUE()", true)
    doc.setCellFormulaStr("Sheet1", "A3", "CONCAT(A1)", "x")
    var ed = openXlsxForEditBytes(doc.saveXlsxBytes())
    let img = ed.saveXlsxBytes()
    let arch = openZipBytes(img)
    let sheetXml = bytesToStr(arch.readEntry("xl/worksheets/sheet1.xml"))
    check "t=\"e\"" in sheetXml
    check "t=\"b\"" in sheetXml
    check "t=\"str\"" in sheetXml
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getCellType("Sheet1", "A1") == ctyError
    check f.getCellValue("Sheet1", "A1") == "#DIV/0!"
    check f.getCellType("Sheet1", "A2") == ctyBool
    check f.getCellValue("Sheet1", "A3") == "x"

suite "xlsx writer W3+ P1 styles depth":
  test "theme/indexed/auto color specs round-trip":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "x")
    let idx = doc.addStyle(XlsxCellStyle(
      hasFont: true,
      font: XlsxFont(name: "Arial", size: 14.0, italic: true,
        underline: "single", colorSpec: themeColorSpec(4, -0.5)),
      hasFill: true,
      fill: XlsxFill(kind: "pattern", pattern: "solid",
        fgSpec: indexedColorSpec(10), bgSpec: autoColorSpec())))
    doc.setCellStyle("Sheet1", "A1", idx)
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    let styles = bytesToStr(arch.readEntry("xl/styles.xml"))
    check "theme=\"4\"" in styles
    check "tint=\"-0.5\"" in styles
    check "indexed=\"10\"" in styles
    check "auto=\"1\"" in styles
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let st = f.getCellStyle("Sheet1", "A1")
    check st.hasFont
    check st.font.colorSpec.kind == "theme"
    check st.font.colorSpec.theme == 4
    check st.font.colorSpec.tint == -0.5
    let fc = st.font.color.toRgb()
    check (fc.r, fc.g, fc.b) == (0x20, 0x38, 0x64) # accent1 at tint -0.5
    check st.hasFill
    check st.fill.fgSpec.kind == "indexed"
    check st.fill.fgSpec.indexed == 10
    let fg = st.fill.fgColor.toRgb()
    check (fg.r, fg.g, fg.b) == (255, 0, 0) # default palette index 10
    check st.fill.bgSpec.kind == "auto"
    check not st.fill.bgColor.valid

  test "gradient authoring by stops and by shading variant":
    let red = Color(r: 1.0, g: 0.0, b: 0.0, a: 1.0, format: cfHex,
      valid: true)
    let green = Color(r: 0.0, g: 1.0, b: 0.0, a: 1.0, format: cfHex,
      valid: true)
    let blue = Color(r: 0.0, g: 0.0, b: 1.0, a: 1.0, format: cfHex,
      valid: true)
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "stops")
    doc.setCellStr("Sheet1", "B1", "shading")
    let byStops = doc.addStyle(XlsxCellStyle(hasFill: true,
      fill: XlsxFill(kind: "gradient", gradientDegree: 90.0,
        gradientStops: @[
          XlsxGradientStop(position: 0.0, color: red,
            spec: rgbColorSpec("FFFF0000")),
          XlsxGradientStop(position: 1.0, color: blue,
            spec: rgbColorSpec("FF0000FF"))])))
    doc.setCellStyle("Sheet1", "A1", byStops)
    let byShading = doc.addStyle(XlsxCellStyle(hasFill: true,
      fill: XlsxFill(kind: "gradient", shading: 4,
        gradientColors: @[red, green])))
    doc.setCellStyle("Sheet1", "B1", byShading)
    expect XlsxError: # one stop for a two-stop variant
      discard doc.addStyle(XlsxCellStyle(hasFill: true,
        fill: XlsxFill(kind: "gradient", shading: 0,
          gradientColors: @[red])))
    expect XlsxError: # no stops and no variant
      discard doc.addStyle(XlsxCellStyle(hasFill: true,
        fill: XlsxFill(kind: "gradient", shading: -1)))
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let fl = f.getCellStyle("Sheet1", "A1").fill
    check fl.kind == "gradient"
    check fl.gradientStops.len == 2
    check fl.gradientStops[1].position == 1.0
    check fl.shading == 0
    let fl2 = f.getCellStyle("Sheet1", "B1").fill
    check fl2.kind == "gradient"
    check fl2.gradientDegree == 180.0
    check fl2.shading == 4

  test "indexed palette carries through open-edit":
    var doc = openXlsxForEdit("tests/fixtures/xlsx/styles_full.xlsx")
    check doc.styleIndexedColors.len == 13
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    check "indexedColors" in bytesToStr(arch.readEntry("xl/styles.xml"))
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.styles.indexedColors.len == 13
    check f.styles.indexedColors[10] == "FFABCDEF"

  test "quotePrefix and pivotButton round-trip":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "x")
    let idx = doc.addStyle(XlsxCellStyle(hasQuotePrefix: true,
      quotePrefix: true, hasPivotButton: true, pivotButton: false))
    doc.setCellStyle("Sheet1", "A1", idx)
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    let styles = bytesToStr(arch.readEntry("xl/styles.xml"))
    check "quotePrefix=\"1\"" in styles
    check "pivotButton=\"0\"" in styles
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.styles.cellXfs[1].hasQuotePrefix
    check f.styles.cellXfs[1].quotePrefix
    check f.styles.cellXfs[1].hasPivotButton
    check not f.styles.cellXfs[1].pivotButton

  test "conditional formatting authoring, dedupe, carry":
    let red = Color(r: 1.0, g: 0.0, b: 0.0, a: 1.0, format: cfHex,
      valid: true)
    var doc = newXlsxDoc()
    doc.setCellNum("Sheet1", "A1", 10.0)
    let dxf = doc.newConditionalStyle(XlsxCellStyle(
      hasFont: true, font: XlsxFont(name: "Calibri", size: 11.0, bold: true),
      hasFill: true,
      fill: XlsxFill(kind: "pattern", pattern: "solid", fgColor: red)))
    check dxf == 0
    check doc.newConditionalStyle(XlsxCellStyle(
      hasFont: true, font: XlsxFont(name: "Calibri", size: 11.0, bold: true),
      hasFill: true,
      fill: XlsxFill(kind: "pattern", pattern: "solid",
        fgColor: red))) == 0 # structural dedupe
    doc.addConditionalFormat("Sheet1", "A1:A10", @[
      XlsxCfRule(cfType: "cellIs", dxfId: dxf, operator: "greaterThan",
        formulas: @["5"])])
    check doc.sheets[0].conditionalFormats[0].rules[0].priority == 1
    doc.addConditionalFormat("Sheet1", "B1", @[
      XlsxCfRule(cfType: "expression", dxfId: dxf,
        formulas: @["A1>5"])])
    doc.addConditionalFormat("Sheet1", "C1:C3", @[
      XlsxCfRule(cfType: "colorScale", dxfId: -1,
        cfvos: @[XlsxCfvo(voType: "min"), XlsxCfvo(voType: "max")],
        colors: @[rgbColorSpec("FF63BE7B"), rgbColorSpec("FFF8696B")])])
    check doc.sheets[0].conditionalFormats[1].rules[0].priority == 2
    check doc.unsetConditionalFormat("Sheet1", "B1")
    check not doc.unsetConditionalFormat("Sheet1", "B1")
    expect XlsxError:
      doc.addConditionalFormat("Sheet1", "A1", @[
        XlsxCfRule(cfType: "bogus")])
    expect XlsxError:
      doc.addConditionalFormat("Sheet1", "A1", @[
        XlsxCfRule(cfType: "cellIs", dxfId: 99, formulas: @["1"])])
    expect XlsxError:
      doc.addConditionalFormat("Sheet1", "A1", @[])
    let img = doc.saveXlsxBytes()
    # CF and dxfs survive a second open-edit round trip.
    var ed = openXlsxForEditBytes(img)
    let f = openXlsxBytes(ed.saveXlsxBytes())
    defer: f.closeXlsx()
    let cfs = f.getConditionalFormats("Sheet1")
    check cfs.len == 2
    check cfs[0].sqref == "A1:A10"
    check cfs[0].rules[0].cfType == "cellIs"
    check cfs[0].rules[0].operator == "greaterThan"
    check cfs[0].rules[0].formulas == @["5"]
    check cfs[0].rules[0].dxfId == 0
    check cfs[0].rules[0].priority == 1
    check f.styles.dxfs.len == 1
    check f.styles.dxfs[0].hasFill
    check f.styles.dxfs[0].fill.pattern == "solid"
    check f.styles.dxfs[0].hasFont and f.styles.dxfs[0].font.bold
    check cfs[1].rules[0].cfType == "colorScale"
    check cfs[1].rules[0].cfvos.len == 2
    check cfs[1].rules[0].colors[0].kind == "rgb"
    check cfs[1].rules[0].colors[0].rgb == "FF63BE7B"

  test "data validation authoring and validation errors":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "B1", "open")
    doc.addDataValidation("Sheet1", XlsxDataValidation(
      sqref: "B1:B5", dvType: "list", allowBlank: true,
      showDropDown: true, showErrorMessage: true, errorStyle: "error",
      errorTitle: "Pick", error: "Choose one", promptTitle: "List",
      prompt: "Pick a value", formula1: "\"open,closed\""))
    doc.addDataValidation("Sheet1", XlsxDataValidation(
      sqref: "C1:C5", dvType: "whole", operator: "between",
      formula1: "1", formula2: "10"))
    expect XlsxError:
      doc.addDataValidation("Sheet1", XlsxDataValidation(
        sqref: "A1", dvType: "bogus", formula1: "1"))
    expect XlsxError: # list without formula1
      doc.addDataValidation("Sheet1", XlsxDataValidation(
        sqref: "A1", dvType: "list"))
    expect XlsxError: # between without formula2
      doc.addDataValidation("Sheet1", XlsxDataValidation(
        sqref: "A1", dvType: "whole", operator: "between", formula1: "1"))
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let dvs = f.getDataValidations("Sheet1")
    check dvs.len == 2
    check dvs[0].dvType == "list"
    check dvs[0].formula1 == "\"open,closed\""
    check dvs[0].allowBlank and dvs[0].showDropDown
    check dvs[0].errorTitle == "Pick"
    check dvs[1].operator == "between"
    check dvs[1].formula2 == "10"

  test "row and column styles apply to rows, cols, existing cells":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "a")
    doc.setCellStr("Sheet1", "B2", "b")
    doc.setCellStr("Sheet1", "C3", "c")
    let idx = doc.addStyle(XlsxCellStyle(numFmtCode: "0.00"))
    doc.setRowStyle("Sheet1", 1, 2, idx)
    # Excelize parity: existing cells in styled rows take the style
    # (asserted through the reader below).
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getCellStyleIdx("Sheet1", "A1") == idx
    check f.getCellStyleIdx("Sheet1", "B2") == idx
    check f.getCellStyleIdx("Sheet1", "C3") == 0
    let sheet = f.getSheet("Sheet1")
    check sheet.rows[0].styleIdx == idx
    check sheet.rows[0].customFormat
    doc.setColStyle("Sheet1", 3, 3, idx)
    let img2 = doc.saveXlsxBytes()
    let g = openXlsxBytes(img2)
    defer: g.closeXlsx()
    check g.getCellStyleIdx("Sheet1", "C3") == idx
    var colOk = false
    for c in g.getSheet("Sheet1").cols:
      if c.hasStyle and c.styleIdx == idx: colOk = true
    check colOk
    expect XlsxError:
      doc.setRowStyle("Sheet1", 1, 2, 99)
    expect XlsxError:
      doc.setColStyle("Sheet1", 3, 2, idx)

suite "xlsx writer W3+ P2a struct carry":
  test "fixture1 sheet/workbook structs survive open-edit":
    var doc = openXlsxForEdit("tests/fixtures/xlsx/fixture1.xlsx")
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let sheet = f.getSheet("Fruit")
    check sheet.state == "visible"
    check sheet.hasPr
    check sheet.pr.hasPageSetUpPr
    check not sheet.pr.pageSetUpPr.fitToPage
    check sheet.views.len == 1
    check sheet.views[0].zoomScale == 100.0
    check sheet.views[0].hasShowGridLines
    check sheet.views[0].showGridLines
    check sheet.views[0].selections.len == 1
    check sheet.views[0].selections[0].activeCell == "A1"
    check sheet.views[0].selections[0].sqref == "A1"
    check sheet.formatPr.hasDefaultColWidth
    check sheet.formatPr.defaultColWidth == 11.53515625
    check sheet.formatPr.hasDefaultRowHeight
    check sheet.formatPr.defaultRowHeight == 12.8
    check not sheet.formatPr.customHeight
    check f.workbookPr.showObjects == "all"
    check f.hasWorkbookProtection
    check f.bookViews.len == 1
    check f.bookViews[0].hasWindowWidth
    check f.bookViews[0].windowWidth == 16384
    check f.bookViews[0].hasActiveTab
    check f.bookViews[0].activeTab == 0
    check f.fileVersion.appName == "Calc"
    check f.calcPr.iterateCount == 100
    check f.calcPr.refMode == "A1"
    check f.calcPr.iterateDelta == 0.001
    check f.calcPr.fullCalcOnLoad # forced at the edit boundary
    let arch = openZipBytes(img)
    check "appName=\"Calc\"" in bytesToStr(
      arch.readEntry("xl/workbook.xml"))

  test "sheet state and active sheet round-trip":
    var doc = newXlsxDoc()
    doc.addSheet("Second")
    doc.addSheet("Third")
    doc.setCellStr("Sheet1", "A1", "one")
    doc.setSheetState("Second", "hidden")
    doc.setActiveSheet("Third")
    expect XlsxError:
      doc.setSheetState("Second", "bogus")
    expect XlsxError:
      doc.setSheetState("Nope", "hidden")
    expect XlsxError:
      doc.setActiveSheet("Nope")
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getSheet("Second").state == "hidden"
    check f.bookViews[0].activeTab == 2
    let arch = openZipBytes(img)
    check "state=\"hidden\"" in bytesToStr(arch.readEntry("xl/workbook.xml"))
    check "tabSelected=\"1\"" in bytesToStr(
      arch.readEntry("xl/worksheets/sheet3.xml"))
    check "tabSelected=\"1\"" notin bytesToStr(
      arch.readEntry("xl/worksheets/sheet1.xml"))

  test "freeze panes model and emit":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "x")
    doc.freezePanes("Sheet1", "C3")
    expect XlsxError:
      doc.freezePanes("Sheet1", "A1")
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let views = f.getSheet("Sheet1").views
    check views.len == 1
    check views[0].hasPane
    check views[0].pane.xSplit == 2.0
    check views[0].pane.ySplit == 2.0
    check views[0].pane.topLeftCell == "C3"
    check views[0].pane.activePane == "bottomRight"
    check views[0].pane.state == "frozen"
    check views[0].selections.len == 3
    check views[0].selections[2].sqref == "C3"
    var doc2 = newXlsxDoc()
    doc2.freezePanes("Sheet1", "A3")
    let g = openXlsxBytes(doc2.saveXlsxBytes())
    defer: g.closeXlsx()
    let v2 = g.getSheet("Sheet1").views[0]
    check v2.pane.activePane == "bottomLeft"
    check v2.pane.xSplit == 0.0
    check v2.pane.ySplit == 2.0

  test "row extra attrs round-trip":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "x")
    doc.sheets[0].rowProps[1] = XlsxRowProps(spans: "1:1",
      customHeight: true, outlineLevel: 2, hasOutlineLevel: true,
      collapsed: true, thickTop: true, thickBot: true, ph: true)
    let f = openXlsxBytes(doc.saveXlsxBytes())
    defer: f.closeXlsx()
    let row = f.getSheet("Sheet1").rows[0]
    check row.spans == "1:1"
    check row.customHeight
    check row.outlineLevel == 2
    check row.collapsed
    check row.thickTop and row.thickBot
    check row.ph

  test "calcPr default and workbook protection round-trip":
    var doc = newXlsxDoc()
    doc.setCellInt("Sheet1", "A1", 1)
    let f0 = openXlsxBytes(doc.saveXlsxBytes())
    defer: f0.closeXlsx()
    check f0.calcPr.calcId == 122211
    check not f0.calcPr.fullCalcOnLoad
    f0.closeXlsx()
    doc.workbookProtection = XlsxWorkbookProtection(lockStructure: true,
      workbookAlgorithmName: "SHA-512", workbookHashValue: "abc",
      workbookSaltValue: "def", workbookSpinCount: 100000)
    doc.hasWorkbookProtection = true
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    let wb = bytesToStr(arch.readEntry("xl/workbook.xml"))
    check "workbookProtection" in wb
    check "lockStructure=\"1\"" in wb
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.hasWorkbookProtection
    check f.workbookProtection.lockStructure
    check f.workbookProtection.workbookHashValue == "abc"
    check f.workbookProtection.workbookSpinCount == 100000

  test "sheetPr tabColor/outlinePr/pageSetUpPr round-trip":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "x")
    doc.sheets[0].hasPr = true
    doc.sheets[0].pr.codeName = "SheetObj"
    doc.sheets[0].pr.filterMode = true
    doc.sheets[0].pr.hasTabColor = true
    doc.sheets[0].pr.tabColorSpec = themeColorSpec(5)
    doc.sheets[0].pr.hasOutlinePr = true
    doc.sheets[0].pr.outlinePr.hasSummaryRight = true
    doc.sheets[0].pr.outlinePr.summaryRight = false
    doc.sheets[0].pr.hasPageSetUpPr = true
    doc.sheets[0].pr.pageSetUpPr.fitToPage = true
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    check "tabColor" in bytesToStr(arch.readEntry("xl/worksheets/sheet1.xml"))
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let pr = f.getSheet("Sheet1").pr
    check pr.codeName == "SheetObj"
    check pr.filterMode
    check pr.hasTabColor
    check pr.tabColorSpec.kind == "theme"
    check pr.tabColorSpec.theme == 5
    check pr.hasOutlinePr
    check pr.outlinePr.hasSummaryRight
    check not pr.outlinePr.summaryRight
    check pr.pageSetUpPr.fitToPage

suite "xlsx writer W3+ P2b print setup":
  test "fixture1 print group survives open-edit":
    var doc = openXlsxForEdit("tests/fixtures/xlsx/fixture1.xlsx")
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let sheet = f.getSheet("Fruit")
    check sheet.hasPrintOptions
    check sheet.printOptions.gridLinesSet
    check not sheet.printOptions.gridLines
    check sheet.hasPageMargins
    check sheet.pageMargins.left == 0.7875
    check sheet.pageMargins.top == 1.05277777777778
    check sheet.hasPageSetup
    check sheet.pageSetup.hasPaperSize
    check sheet.pageSetup.paperSize == 9
    check sheet.pageSetup.orientation == "portrait"
    check sheet.pageSetup.scale == 100
    check sheet.pageSetup.hasFitToWidth
    check sheet.pageSetup.fitToWidth == 1
    check sheet.hasHeaderFooter
    check "&\"Times New Roman\"&12&A" in sheet.headerFooter.oddHeader
    check "&P" in sheet.headerFooter.oddFooter

  test "print setters and breaks round-trip":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "x")
    doc.setPrintOptions("Sheet1", XlsxPrintOptions(headings: true,
      horizontalCentered: true))
    doc.setPageMargins("Sheet1", XlsxPageMargins(left: 0.25, right: 0.5,
      top: 0.75, bottom: 1.0, header: 0.3, footer: 0.3))
    doc.setPageSetup("Sheet1", XlsxPageSetup(orientation: "landscape",
      paperSize: 1, hasPaperSize: true, fitToWidth: 1, hasFitToWidth: true,
      fitToHeight: 0, hasFitToHeight: true, scale: 85))
    doc.setHeaderFooter("Sheet1", XlsxHeaderFooter(
      oddFooter: "Page &P of &N", differentOddEven: true))
    doc.addRowBreak("Sheet1", 5)
    doc.addColBreak("Sheet1", 2, manual = false)
    expect XlsxError:
      doc.setPageSetup("Sheet1", XlsxPageSetup(orientation: "sideways"))
    expect XlsxError:
      doc.addRowBreak("Sheet1", 0)
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    let xml = bytesToStr(arch.readEntry("xl/worksheets/sheet1.xml"))
    check "<rowBreaks" in xml
    check "manualBreakCount=\"1\"" in xml
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let sheet = f.getSheet("Sheet1")
    check sheet.hasPrintOptions
    check sheet.printOptions.headings
    check sheet.printOptions.horizontalCentered
    check sheet.pageMargins.left == 0.25
    check sheet.pageMargins.bottom == 1.0
    check sheet.pageSetup.orientation == "landscape"
    check sheet.pageSetup.paperSize == 1
    check sheet.pageSetup.fitToHeight == 0
    check sheet.headerFooter.oddFooter == "Page &P of &N"
    check sheet.headerFooter.differentOddEven
    check sheet.hasRowBreaks
    check sheet.rowBreaks.brks.len == 1
    check sheet.rowBreaks.brks[0].id == 5
    check sheet.rowBreaks.brks[0].man
    check sheet.rowBreaks.manualBreakCount == 1
    check sheet.hasColBreaks
    check sheet.colBreaks.brks[0].id == 2
    check not sheet.colBreaks.brks[0].man

suite "xlsx writer W3+ P2c sheet extras":
  test "protection/filter/sort/phonetic/refs/preserved survive open-edit":
    var w = newZipWriter()
    w.addFile("_rels/.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>""")
    w.addFile("xl/workbook.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Data" sheetId="1" r:id="rId1"/></sheets></workbook>""")
    w.addFile("xl/_rels/workbook.xml.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>""")
    w.addFile("xl/styles.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><fonts count="1"><font><sz val="11"/><name val="Calibri"/></font></fonts><fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills><borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs><cellXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/></cellXfs></styleSheet>""")
    w.addFile("xl/worksheets/sheet1.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><dimension ref="A1:B6"/><sheetViews><sheetView tabSelected="1" workbookViewId="0"><selection activeCell="A1" sqref="A1"/></sheetView></sheetViews><sheetFormatPr defaultRowHeight="15"/><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>hdr</t></is></c><c r="B1" t="inlineStr"><is><t>val</t></is></c></row><row r="2"><c r="A2"><v>1</v></c><c r="B2"><v>2</v></c></row></sheetData><sheetCalcPr calcId="124519" fullCalcOnLoad="1"/><sheetProtection sheet="1" objects="1" formatCells="1" password="secret"/><scenarios><scenario name="S1"/></scenarios><autoFilter ref="A1:B5"><filterColumn colId="0"><filters blank="1"><filter val="open"/></filters></filterColumn><filterColumn colId="1" hiddenButton="1"><customFilters and="1"><customFilter operator="equal" val="x"/></customFilters></filterColumn></autoFilter><sortState ref="A1:B5" columnSort="1"><sortCondition ref="A1:A5" descending="1"/></sortState><mergeCells count="1"><mergeCell ref="A6:B6"/></mergeCells><phoneticPr alignment="center" fontId="2" type="full"/><ignoredErrors><ignoredError sqref="B2" numberStoredAsText="1" evalError="1"/></ignoredErrors><smartTags><smartTag type="x" ref="A1"/></smartTags><drawing r:id="rIdD"/><legacyDrawing r:id="rIdL"/><picture r:id="rIdP"/><oleObjects><oleObject progId="Excel.Application"/></oleObjects><tableParts count="2"><tablePart r:id="rIdT1"/><tablePart r:id="rIdT2"/></tableParts><extLst><ext uri="{123}"><foo>bar</foo></ext></extLst></worksheet>""")
    var doc = openXlsxForEditBytes(w.toBytes())
    doc.setCellStr("Data", "A2", "edited")
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getCellValue("Data", "A1") == "hdr"
    check f.getCellValue("Data", "A2") == "edited"
    let sheet = f.getSheet("Data")
    check sheet.hasSheetProtection
    check sheet.sheetProtection.sheet
    check sheet.sheetProtection.objects
    check sheet.sheetProtection.formatCells
    check sheet.sheetProtection.password == "secret"
    check sheet.hasAutoFilter
    check sheet.autoFilter.`ref` == "A1:B5"
    check sheet.autoFilter.columns.len == 2
    check sheet.autoFilter.columns[0].hasFilters
    check sheet.autoFilter.columns[0].filters.blank
    check sheet.autoFilter.columns[0].filters.filters[0].val == "open"
    check sheet.autoFilter.columns[1].hiddenButton
    check sheet.autoFilter.columns[1].hasCustomFilters
    check sheet.autoFilter.columns[1].customFilters.andJoin
    check sheet.autoFilter.columns[1].customFilters.filters[0].operator == "equal"
    check sheet.hasSortState
    check sheet.sortState.columnSort
    check "sortCondition" in sheet.sortState.conditionsXml
    check sheet.hasPhoneticPr
    check sheet.phoneticPr.alignment == "center"
    check sheet.phoneticPr.hasFontId
    check sheet.phoneticPr.fontId == 2
    check sheet.phoneticPr.phoneticType == "full"
    check sheet.hasIgnoredErrors
    check sheet.ignoredErrors[0].sqref == "B2"
    check sheet.ignoredErrors[0].numberStoredAsText
    check sheet.ignoredErrors[0].evalError
    check sheet.drawingRid == "rIdD"
    check sheet.legacyDrawingRid == "rIdL"
    check sheet.pictureRid == "rIdP"
    check sheet.tableParts == @["rIdT1", "rIdT2"]
    var preservedTags: seq[string] = @[]
    for p in sheet.preserved: preservedTags.add p.tag
    check "sheetCalcPr" in preservedTags
    check "scenarios" in preservedTags
    check "smartTags" in preservedTags
    check "oleObjects" in preservedTags
    check "extLst" in preservedTags
    let arch = openZipBytes(img)
    let xml = bytesToStr(arch.readEntry("xl/worksheets/sheet1.xml"))
    check "<scenario" in xml # preserved scenarios content
    check "Excel.Application" in xml # preserved oleObjects content
    let order = ["<sheetCalcPr", "<sheetProtection", "<scenarios",
      "<autoFilter", "<sortState", "<mergeCells", "<phoneticPr",
      "<ignoredErrors", "<drawing r:id", "<picture", "<oleObjects",
      "<tableParts", "<extLst"]
    var last = -1
    for tag in order:
      let pos = xml.find(tag)
      check pos > last
      last = pos

  test "P2c setters round-trip and validation":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "hdr")
    doc.setAutoFilter("Sheet1", "A1:B3", @[
      XlsxFilterColumn(colId: 0, hasFilters: true,
        filters: XlsxFilters(blank: true,
          filters: @[XlsxFilterItem(val: "open")])),
      XlsxFilterColumn(colId: 1, hiddenButton: true)])
    doc.setSortState("Sheet1", XlsxSortState(columnSort: true,
      `ref`: "A1:B3",
      conditionsXml: "<sortCondition ref=\"A1:A3\" descending=\"1\"/>"))
    doc.protectSheet("Sheet1", XlsxSheetProtection(sheet: true,
      formatCells: true, password: "hash"))
    doc.setPhoneticPr("Sheet1", XlsxPhoneticPr(alignment: "center",
      fontId: 1, hasFontId: true))
    doc.setIgnoredErrors("Sheet1", @[XlsxIgnoredError(sqref: "A1",
      numberStoredAsText: true)])
    doc.addTablePartRef("Sheet1", "rIdT1")
    doc.addTablePartRef("Sheet1", "rIdT2")
    expect XlsxError:
      doc.setAutoFilter("Sheet1", "ZZZ9")
    expect XlsxError:
      doc.addTablePartRef("Sheet1", "")
    expect XlsxError:
      doc.setSortState("Sheet1", XlsxSortState())
    let f = openXlsxBytes(doc.saveXlsxBytes())
    defer: f.closeXlsx()
    let sheet = f.getSheet("Sheet1")
    check sheet.hasAutoFilter
    check sheet.autoFilter.columns[0].filters.filters[0].val == "open"
    check sheet.hasSortState
    check "sortCondition" in sheet.sortState.conditionsXml
    check sheet.hasSheetProtection
    check sheet.sheetProtection.sheet
    check sheet.sheetProtection.password == "hash"
    check sheet.hasPhoneticPr and sheet.phoneticPr.fontId == 1
    check sheet.ignoredErrors[0].numberStoredAsText
    check sheet.tableParts == @["rIdT1", "rIdT2"]
    var doc2 = newXlsxDoc()
    doc2.setAutoFilter("Sheet1", "A1:B2")
    doc2.clearAutoFilter("Sheet1")
    let arch = openZipBytes(doc2.saveXlsxBytes())
    check "<autoFilter" notin bytesToStr(
      arch.readEntry("xl/worksheets/sheet1.xml"))

suite "xlsx writer W3+ P2d package graph":
  test "rels/content-types/workbook extras/app/custom survive open-edit":
    let drawingBytes = strToBytes("<drawing-marker/>")
    var w = newZipWriter()
    w.addFile("[Content_Types].xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/><Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/><Override PartName="/xl/theme/theme1.xml" ContentType="application/vnd.openxmlformats-officedocument.theme+xml"/><Override PartName="/xl/drawings/drawing1.xml" ContentType="application/vnd.openxmlformats-officedocument.drawing+xml"/><Override PartName="/xl/externalLinks/externalLink1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.externalLink+xml"/><Override PartName="/xl/pivotCache/pivotCacheDefinition1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.pivotCacheDefinition+xml"/><Override PartName="/xl/tables/table1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.table+xml"/><Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/><Override PartName="/docProps/app.xml" ContentType="application/vnd.openxmlformats-officedocument.extended-properties+xml"/><Override PartName="/docProps/custom.xml" ContentType="application/vnd.openxmlformats-officedocument.custom-properties+xml"/></Types>""")
    w.addFile("_rels/.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/><Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties" Target="docProps/app.xml"/></Relationships>""")
    w.addFile("xl/workbook.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" conformance="transitional"><fileVersion appName="Calc" lastEdited="6" lowestEdited="6" rupBuild="1"/><workbookPr/><bookViews><workbookView xWindow="0" yWindow="0" windowWidth="100" windowHeight="100" activeTab="0"/></bookViews><sheets><sheet name="Data" sheetId="1" r:id="rId2"/></sheets><functionGroups builtInGroupCount="1"><functionGroup name="STATS"/></functionGroups><externalReferences><externalReference r:id="rId1"/></externalReferences><calcPr calcId="124519"/><pivotCaches><pivotCache cacheId="0" r:id="rId5"/></pivotCaches><fileRecoveryPr autoRecover="1"/><extLst><ext uri="{9}"/></extLst></workbook>""")
    w.addFile("xl/_rels/workbook.xml.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/externalLink" Target="externalLinks/externalLink1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/><Relationship Id="rId4" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/theme" Target="theme/theme1.xml"/><Relationship Id="rId5" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/pivotCacheDefinition" Target="pivotCache/pivotCacheDefinition1.xml"/></Relationships>""")
    w.addFile("xl/worksheets/sheet1.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><dimension ref="A1"/><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>hdr</t></is></c></row></sheetData><drawing r:id="rId1"/><tableParts count="1"><tablePart r:id="rId2"/></tableParts></worksheet>""")
    w.addFile("xl/worksheets/_rels/sheet1.xml.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/drawing" Target="../drawings/drawing1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/table" Target="../tables/table1.xml"/></Relationships>""")
    w.addFile("xl/styles.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><fonts count="1"><font><sz val="11"/><name val="Calibri"/></font></fonts><fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills><borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs><cellXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/></cellXfs></styleSheet>""")
    w.addFile("xl/theme/theme1.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<a:theme xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" name="Office Theme"><a:themeElements><a:clrScheme name="Office"><a:dk1><a:srgbClr val="000000"/></a:dk1><a:lt1><a:srgbClr val="FFFFFF"/></a:lt1><a:dk2><a:srgbClr val="44546A"/></a:dk2><a:lt2><a:srgbClr val="E7E6E6"/></a:lt2><a:accent1><a:srgbClr val="4472C4"/></a:accent1><a:accent2><a:srgbClr val="ED7D31"/></a:accent2><a:accent3><a:srgbClr val="A5A5A5"/></a:accent3><a:accent4><a:srgbClr val="FFC000"/></a:accent4><a:accent5><a:srgbClr val="5B9BD5"/></a:accent5><a:accent6><a:srgbClr val="70AD47"/></a:accent6><a:hlink><a:srgbClr val="0563C1"/></a:hlink><a:folHlink><a:srgbClr val="954F72"/></a:folHlink></a:clrScheme></a:themeElements></a:theme>""")
    w.addFile("xl/drawings/drawing1.xml", drawingBytes)
    w.addFile("xl/externalLinks/externalLink1.xml", strToBytes("<externalLink-marker/>"))
    w.addFile("xl/pivotCache/pivotCacheDefinition1.xml", strToBytes("<pivot-cache-marker/>"))
    w.addFile("xl/tables/table1.xml", strToBytes("<table-marker/>"))
    w.addFile("docProps/core.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties"/>""")
    w.addFile("docProps/app.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties" xmlns:vt="http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes"><Template>Normal.dotm</Template><Manager>Mgr</Manager><Company>ACME</Company><Application>TestApp</Application><AppVersion>15.0</AppVersion></Properties>""")
    w.addFile("docProps/custom.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/custom-properties" xmlns:vt="http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes"><property fmtid="{D5CDD505-2E9C-101B-9397-08002B2CF9AE}" pid="2" name="Count"><vt:i4>42</vt:i4></property><property fmtid="{D5CDD505-2E9C-101B-9397-08002B2CF9AE}" pid="3" name="Owner"><vt:lpwstr>Alice</vt:lpwstr></property><property fmtid="{D5CDD505-2E9C-101B-9397-08002B2CF9AE}" pid="4" name="Flag"><vt:bool>true</vt:bool></property></Properties>""")
    var doc = openXlsxForEditBytes(w.toBytes())
    check doc.conformance == "transitional"
    check doc.externalReferences == @["rId1"]
    check doc.pivotCaches.len == 1
    check doc.pivotCaches[0].rid == "rId5"
    check doc.functionGroups[0].name == "STATS"
    check doc.hasFileRecoveryPr and doc.fileRecoveryPr.autoRecover
    doc.setCellStr("Data", "A1", "edited")
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    check arch.readEntry("xl/drawings/drawing1.xml") == drawingBytes
    check arch.readEntry("xl/externalLinks/externalLink1.xml") ==
      strToBytes("<externalLink-marker/>")
    let wbXml = bytesToStr(arch.readEntry("xl/workbook.xml"))
    check "conformance=\"transitional\"" in wbXml
    check "r:id=\"rId2\"" in wbXml # generated sheet id skips carried rId1
    check "name=\"STATS\"" in wbXml
    check "r:id=\"rId5\"" in wbXml # pivotCache ref keeps source id
    check "autoRecover=\"1\"" in wbXml
    check "<extLst" in wbXml
    let wbRels = bytesToStr(arch.readEntry("xl/_rels/workbook.xml.rels"))
    check "Id=\"rId1\"" in wbRels # externalLink keeps rId1
    check "externalLinks/externalLink1.xml" in wbRels
    check "Id=\"rId2\"" in wbRels # worksheet generated at rId2
    check "pivotCache/pivotCacheDefinition1.xml" in wbRels
    let sheetRels = bytesToStr(
      arch.readEntry("xl/worksheets/_rels/sheet1.xml.rels"))
    check "Id=\"rId1\"" in sheetRels
    check "../drawings/drawing1.xml" in sheetRels
    check "Id=\"rId2\"" in sheetRels
    check "../tables/table1.xml" in sheetRels
    let cts = bytesToStr(arch.readEntry("[Content_Types].xml"))
    check "/xl/drawings/drawing1.xml" in cts
    check "drawing+xml" in cts
    check "pivotCacheDefinition+xml" in cts
    check "/xl/tables/table1.xml" in cts
    let appXml = bytesToStr(arch.readEntry("docProps/app.xml"))
    check "<Manager>Mgr</Manager>" in appXml
    check "<Company>ACME</Company>" in appXml
    check "<Application>TestApp</Application>" in appXml
    check ">Data<" in appXml # TitlesOfParts regenerated
    let custXml = bytesToStr(arch.readEntry("docProps/custom.xml"))
    check "<vt:i4>42</vt:i4>" in custXml
    check "<vt:bool>true</vt:bool>" in custXml
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getSheetList() == @["Data"]
    check f.getCellValue("Data", "A1") == "edited"
    check f.getAppProps()["Manager"] == "Mgr"
    check f.getCustomProps()["Count"] == "42"
    check f.getCustomProps()["Owner"] == "Alice"
    check f.getCustomProps()["Flag"] == "true"
    check f.customPropsList.len == 3
    check f.customPropsList[0].vtType == "i4"

  test "hyperlink ids skip carried sheet rel ids":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "link")
    doc.addHyperlink("Sheet1", "A1", "https://example.com")
    doc.packageRels["xl/worksheets/sheet1.xml"] = @[
      XlsxRelEntry(id: "rIdH1", target: "../drawings/drawing1.xml",
        relType: "http://schemas.openxmlformats.org/officeDocument/2006/relationships/drawing")]
    doc.rawParts["xl/drawings/drawing1.xml"] = strToBytes("<drawing/>")
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    let rels = bytesToStr(
      arch.readEntry("xl/worksheets/_rels/sheet1.xml.rels"))
    check "Id=\"rIdH1\"" in rels # carried drawing keeps its id
    check "Id=\"rIdH2\"" in rels # hyperlink minted past the collision
    check "https://example.com" in rels
    let sheetXml = bytesToStr(arch.readEntry("xl/worksheets/sheet1.xml"))
    check "r:id=\"rIdH2\"" in sheetXml
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let (found, link) = f.getCellHyperlink("Sheet1", "A1")
    check found
    check link.target == "https://example.com"

  test "root rels carried entries remap on collision":
    var doc = newXlsxDoc()
    doc.setCellInt("Sheet1", "A1", 1)
    doc.packageRels[""] = @[XlsxRelEntry(id: "rId1",
      target: "docProps/thumbnail.jpeg",
      relType: "http://schemas.openxmlformats.org/package/2006/relationships/metadata/thumbnail")]
    let arch = openZipBytes(doc.saveXlsxBytes())
    let rels = bytesToStr(arch.readEntry("_rels/.rels"))
    check "officeDocument" in rels
    check "Id=\"rIdC1\"" in rels
    check "docProps/thumbnail.jpeg" in rels

suite "xlsx writer W3+ P3 edit ops":
  test "clearCell removes values and fails loudly when absent":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "gone")
    doc.setCellNum("Sheet1", "A2", 2.5)
    check doc.sstTotal == 1
    doc.clearCell("Sheet1", "A1")
    check doc.sstTotal == 0
    expect XlsxError:
      doc.clearCell("Sheet1", "A1") # already gone
    expect XlsxError:
      doc.clearCell("Nope", "A2")
    let f = openXlsxBytes(doc.saveXlsxBytes())
    defer: f.closeXlsx()
    check f.getCellValue("Sheet1", "A1") == ""
    check f.getCellValue("Sheet1", "A2") == "2.5"

  test "removeMerge and removeHyperlink":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "top")
    doc.addMerge("Sheet1", "A1:B2")
    doc.addHyperlink("Sheet1", "A1", "https://example.com")
    doc.addHyperlink("Sheet1", "C1", "https://nim-lang.org")
    check doc.removeHyperlink("Sheet1", "C1") == 1
    expect XlsxError:
      discard doc.removeHyperlink("Sheet1", "C1")
    doc.removeMerge("Sheet1", "B2:A1") # reversed spelling matches bounds
    expect XlsxError:
      doc.removeMerge("Sheet1", "A1:B2")
    let f = openXlsxBytes(doc.saveXlsxBytes())
    defer: f.closeXlsx()
    check not f.isMerged("Sheet1", "B2")
    check f.getCellValue("Sheet1", "A1") == "top"
    check f.getCellValue("Sheet1", "B2") == ""
    let (found, link) = f.getCellHyperlink("Sheet1", "A1")
    check found
    check link.target == "https://example.com"
    let (found2, _) = f.getCellHyperlink("Sheet1", "C1")
    check not found2

  test "removeSheet drops scoped names and fixes activeTab":
    var doc = newXlsxDoc()
    doc.addSheet("Second")
    doc.addSheet("Third")
    doc.setCellStr("Second", "A1", "two")
    doc.addDefinedName("Everywhere", "Sheet1!$A$1")
    doc.addDefinedName("Local", "Second!$A$1", scope = "Second")
    doc.setActiveSheet("Third")
    doc.removeSheet("Second")
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getSheetList() == @["Sheet1", "Third"]
    let names = f.getDefinedNames()
    check names.len == 1
    check names[0].name == "Everywhere"
    check f.bookViews[0].activeTab == 1 # Third followed the removal
    expect XlsxError:
      doc.removeSheet("Second") # already gone
    var solo = newXlsxDoc()
    expect XlsxError:
      solo.removeSheet("Sheet1") # last sheet

  test "removing the active sheet resets activeTab to 0":
    var doc = newXlsxDoc()
    doc.addSheet("Second")
    doc.setActiveSheet("Second")
    doc.removeSheet("Second")
    let f = openXlsxBytes(doc.saveXlsxBytes())
    defer: f.closeXlsx()
    check f.getSheetList() == @["Sheet1"]
    check f.bookViews[0].activeTab == 0

  test "renameSheet updates scope and hyperlink locations":
    var doc = newXlsxDoc()
    doc.addSheet("Second")
    doc.setCellStr("Sheet1", "A1", "jump")
    doc.setCellStr("Second", "A1", "target")
    doc.addHyperlink("Sheet1", "A1", "", location = "Second!A1")
    doc.addDefinedName("Local", "Second!$A$1", scope = "Second")
    expect XlsxError:
      doc.renameSheet("Second", "Sheet1") # duplicate
    expect XlsxError:
      doc.renameSheet("Second", "bad/name")
    expect XlsxError:
      doc.renameSheet("Nope", "Data")
    doc.renameSheet("Second", "Data 2")
    doc.setCellNum("Data 2", "B1", 7.0)
    let f = openXlsxBytes(doc.saveXlsxBytes())
    defer: f.closeXlsx()
    check f.getSheetList() == @["Sheet1", "Data 2"]
    check f.getCellValue("Data 2", "B1") == "7"
    let names = f.getDefinedNames()
    check names[0].scope == "Data 2"
    let (found, link) = f.getCellHyperlink("Sheet1", "A1")
    check found
    check link.location == "'Data 2'!A1" or link.location == "Data 2!A1"
    check link.location.endsWith("!A1")
    check "Data 2" in link.location

  test "moveSheet reorders and activeTab follows":
    var doc = newXlsxDoc()
    doc.addSheet("Second")
    doc.addSheet("Third")
    doc.setCellStr("Third", "A1", "three")
    doc.setActiveSheet("Second")
    doc.moveSheet("Third", 0)
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getSheetList() == @["Third", "Sheet1", "Second"]
    check f.getCellValue("Third", "A1") == "three"
    check f.bookViews[0].activeTab == 2
    expect XlsxError:
      doc.moveSheet("Third", 3)
    expect XlsxError:
      doc.moveSheet("Nope", 0)
    doc.moveSheet("Third", 0) # no-op at current position

suite "xlsx writer W4a chartsheets":
  test "chartsheet carries through open-edit in workbook order":
    let chartBytes = strToBytes("<chart-marker/>")
    var w = newZipWriter()
    w.addFile("_rels/.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>""")
    w.addFile("xl/workbook.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><bookViews><workbookView xWindow="0" yWindow="0" windowWidth="100" windowHeight="100" activeTab="1"/></bookViews><sheets><sheet name="Chart1" sheetId="2" r:id="rId1"/><sheet name="Sheet1" sheetId="1" r:id="rId2"/></sheets></workbook>""")
    w.addFile("xl/_rels/workbook.xml.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/chartsheet" Target="chartsheets/sheet2.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>""")
    w.addFile("xl/worksheets/sheet1.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>data</t></is></c></row></sheetData></worksheet>""")
    w.addFile("xl/chartsheets/sheet2.xml", chartBytes)
    w.addFile("xl/styles.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><fonts count="1"><font><sz val="11"/><name val="Calibri"/></font></fonts><fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills><borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs><cellXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/></cellXfs></styleSheet>""")
    var doc = openXlsxForEditBytes(w.toBytes())
    check doc.sheets.len == 2
    check doc.sheets[0].isChartSheet
    check doc.sheets[0].name == "Chart1"
    check doc.sheets[0].chartPart == "xl/chartsheets/sheet2.xml"
    check not doc.sheets[1].isChartSheet
    expect XlsxError:
      doc.setCellStr("Chart1", "A1", "nope")
    doc.setCellStr("Sheet1", "A1", "edited")
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    check arch.readEntry("xl/chartsheets/sheet2.xml") == chartBytes
    check "/chartsheet" in bytesToStr(arch.readEntry("xl/_rels/workbook.xml.rels"))
    check "chartsheets/sheet2.xml" in bytesToStr(
      arch.readEntry("xl/_rels/workbook.xml.rels"))
    let cts = bytesToStr(arch.readEntry("[Content_Types].xml"))
    check "/xl/chartsheets/sheet2.xml" in cts
    check "chartsheet+xml" in cts
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getSheetList() == @["Chart1", "Sheet1"]
    check f.sheetKinds["Chart1"] == "chartsheet"
    check f.sheetKinds["Sheet1"] == "worksheet"
    check f.getCellValue("Sheet1", "A1") == "edited"
    # Removing the chartsheet drops its sheet entry and rel.
    var ed = openXlsxForEditBytes(img)
    ed.removeSheet("Chart1")
    let g = openXlsxBytes(ed.saveXlsxBytes())
    defer: g.closeXlsx()
    check g.getSheetList() == @["Sheet1"]

suite "xlsx writer W4b array formulas":
  test "array and dataTable anchors survive open-edit":
    var w = newZipWriter()
    w.addFile("_rels/.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>""")
    w.addFile("xl/workbook.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Sheet1" sheetId="1" r:id="rId1"/></sheets></workbook>""")
    w.addFile("xl/_rels/workbook.xml.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>""")
    w.addFile("xl/worksheets/sheet1.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1"><v>2</v></c><c r="D1"><f t="dataTable" ref="D1:E2" dt2D="1" dtr="1" r1="A1" r2="A2"/><v>9</v></c></row><row r="2"><c r="B2" t="str"><f t="array" ref="B2:C3">SUM(A1:A2*B1:B2)</f><v>arr</v></c><c r="C2"><v>1</v></c></row><row r="3"><c r="B3"><v>2</v></c><c r="C3"><v>3</v></c></row></sheetData></worksheet>""")
    var doc = openXlsxForEditBytes(w.toBytes())
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    let xml = bytesToStr(arch.readEntry("xl/worksheets/sheet1.xml"))
    check "t=\"array\"" in xml
    check "ref=\"B2:C3\"" in xml
    check "t=\"dataTable\"" in xml
    check "dt2D=\"1\"" in xml
    check "r1=\"A1\"" in xml
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getCellFormula("Sheet1", "B2") == "SUM(A1:A2*B1:B2)"
    check f.getCellValue("Sheet1", "B2") == "arr"
    check f.getCellValue("Sheet1", "C3") == "3"
    check f.getCellValue("Sheet1", "D1") == "9"

  test "array formula setters author anchors":
    var doc = newXlsxDoc()
    doc.setCellNum("Sheet1", "C2", 1.0)
    doc.setCellNum("Sheet1", "B3", 2.0)
    doc.setCellArrayFormulaValue("Sheet1", "B2:C3",
      "SUM(A1:A2*B1:B2)", 42.0)
    doc.setCellArrayFormulaStr("Sheet1", "E1:F2", "TEXT(A1)", "out")
    expect XlsxError:
      doc.setCellArrayFormulaValue("Sheet1", "B2:C3", "", 1.0)
    expect XlsxError:
      doc.setCellArrayFormula("Sheet1", "bogus", "SUM(A1)")
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    let xml = bytesToStr(arch.readEntry("xl/worksheets/sheet1.xml"))
    check "ref=\"B2:C3\"" in xml
    check "ref=\"E1:F2\"" in xml
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getCellFormula("Sheet1", "B2") == "SUM(A1:A2*B1:B2)"
    check f.getCellValue("Sheet1", "B2") == "42"
    check f.getCellValue("Sheet1", "C2") == "1"
    check f.getCellFormula("Sheet1", "E1") == "TEXT(A1)"
    check f.getCellValue("Sheet1", "E1") == "out"
    # Anchor round-trips through open-edit unchanged.
    var ed = openXlsxForEditBytes(img)
    let g = openXlsxBytes(ed.saveXlsxBytes())
    defer: g.closeXlsx()
    check g.getCellFormula("Sheet1", "B2") == "SUM(A1:A2*B1:B2)"
    check g.getCellFormula("Sheet1", "E1") == "TEXT(A1)"

suite "xlsx writer W4c tables":
  test "addTable derives columns and emits part, rel, override":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "Region")
    doc.setCellStr("Sheet1", "B1", "Qty")
    doc.setCellStr("Sheet1", "C1", "Price")
    doc.setCellStr("Sheet1", "A2", "East")
    doc.setCellNum("Sheet1", "B2", 3.0)
    doc.setCellNum("Sheet1", "C2", 2.5)
    doc.setCellStr("Sheet1", "A3", "West")
    doc.setCellNum("Sheet1", "B3", 5.0)
    doc.setCellNum("Sheet1", "C3", 4.0)
    let num = doc.addTable("Sheet1", XlsxTable(name: "Sales",
      `ref`: "A1:C3", styleName: "TableStyleMedium2",
      hasShowRowStripes: true, showRowStripes: true))
    check num == 1
    check doc.sheets[0].tables[0].columns.len == 3
    check doc.sheets[0].tables[0].columns[1].name == "Qty"
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    let tableXml = bytesToStr(arch.readEntry("xl/tables/table1.xml"))
    check "name=\"Sales\"" in tableXml
    check "ref=\"A1:C3\"" in tableXml
    check "name=\"Region\"" in tableXml
    check "TableStyleMedium2" in tableXml
    check "showRowStripes=\"1\"" in tableXml
    let sheetXml = bytesToStr(arch.readEntry("xl/worksheets/sheet1.xml"))
    check "<tableParts" in sheetXml
    check "r:id=\"rIdT1\"" in sheetXml
    let rels = bytesToStr(arch.readEntry("xl/worksheets/_rels/sheet1.xml.rels"))
    check "Id=\"rIdT1\"" in rels
    check "../tables/table1.xml" in rels
    check "/table\"" in rels or "/table<" in rels or "relationships/table" in rels
    let cts = bytesToStr(arch.readEntry("[Content_Types].xml"))
    check "/xl/tables/table1.xml" in cts
    check "spreadsheetml.table+xml" in cts
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getCellValue("Sheet1", "A2") == "East"
    check f.getCellValue("Sheet1", "C3") == "4"

  test "addTable validation and numbering past carried parts":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "H1")
    doc.setCellStr("Sheet1", "B1", "H2")
    doc.setCellNum("Sheet1", "A2", 1.0)
    doc.setCellNum("Sheet1", "B2", 2.0)
    doc.setCellNum("Sheet1", "A5", 9.0) # B5 header missing below
    discard doc.addTable("Sheet1", XlsxTable(name: "Tab1", `ref`: "A1:B2"))
    expect XlsxError: # duplicate name
      discard doc.addTable("Sheet1", XlsxTable(name: "Tab1", `ref`: "A5:B6"))
    expect XlsxError: # overlap
      discard doc.addTable("Sheet1", XlsxTable(name: "Tab2", `ref`: "B1:C3"))
    expect XlsxError: # bad name
      discard doc.addTable("Sheet1", XlsxTable(name: "1Bad", `ref`: "A5:B6"))
    expect XlsxError: # single row
      discard doc.addTable("Sheet1", XlsxTable(name: "Tab3", `ref`: "A5:B5"))
    expect XlsxError: # missing header cell B5 for derived columns
      discard doc.addTable("Sheet1", XlsxTable(name: "Tab4", `ref`: "A5:B6"))
    # Numbering skips a carried raw table part.
    var doc2 = newXlsxDoc()
    doc2.rawParts["xl/tables/table1.xml"] = strToBytes("<carried/>")
    doc2.setCellStr("Sheet1", "A1", "H")
    doc2.setCellNum("Sheet1", "A2", 1.0)
    let n2 = doc2.addTable("Sheet1", XlsxTable(`ref`: "A1:A2"))
    check n2 == 2
    check doc2.sheets[0].tables[0].name == "Table2" # auto-assigned
    let arch = openZipBytes(doc2.saveXlsxBytes())
    check arch.findEntry("xl/tables/table2.xml") >= 0
    check arch.readEntry("xl/tables/table1.xml") == strToBytes("<carried/>")

  test "explicit columns and totalsRowCount emit":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "x")
    doc.setCellNum("Sheet1", "A2", 1.0)
    doc.setCellNum("Sheet1", "A3", 2.0)
    discard doc.addTable("Sheet1", XlsxTable(name: "Nums", `ref`: "A1:A3",
      totalsRowCount: 1,
      columns: @[XlsxTableColumn(name: "Value")]))
    let arch = openZipBytes(doc.saveXlsxBytes())
    let xml = bytesToStr(arch.readEntry("xl/tables/table1.xml"))
    check "totalsRowCount=\"1\"" in xml
    check "name=\"Value\"" in xml
    check "ref=\"A1:A2\"" in xml # autoFilter excludes totals row

suite "xlsx writer W4d pictures":
  test "addPicture emits media, drawing, rels, content types":
    let png1 = makePng(4, 2)
    let png2 = makePng(1, 1)
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "x")
    check doc.addPicture("Sheet1", XlsxPicture(bytes: png1, cell: "B2")) == 1
    check doc.addPicture("Sheet1", XlsxPicture(bytes: png1, cell: "C3")) == 1
    check doc.addPicture("Sheet1", XlsxPicture(bytes: png2, cell: "E5")) == 2
    check doc.addPicture("Sheet1", XlsxPicture(
      bytes: strToBytes("<svg/>"), ext: "svg", cell: "G1",
      widthEmu: 100000, heightEmu: 50000)) == 3
    expect XlsxError:
      discard doc.addPicture("Sheet1", XlsxPicture(cell: "A1"))
    expect XlsxError:
      discard doc.addPicture("Sheet1", XlsxPicture(bytes: png1, ext: "xyz",
        cell: "A1"))
    expect XlsxError:
      discard doc.addPicture("Sheet1", XlsxPicture(bytes: png1, cell: "bogus"))
    expect XlsxError: # svg without explicit EMU size cannot sniff
      discard doc.addPicture("Sheet1", XlsxPicture(
        bytes: strToBytes("<svg/>"), ext: "svg", cell: "A1"))
    expect XlsxError:
      discard doc.addPicture("Sheet1", XlsxPicture(bytes: png1, cell: "A1",
        offsetXEmu: -1))
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    check arch.readEntry("xl/media/image1.png") == png1
    check arch.readEntry("xl/media/image2.png") == png2
    let drawing = bytesToStr(arch.readEntry("xl/drawings/drawing1.xml"))
    check "oneCellAnchor" in drawing
    check "image1.png" in drawing
    check "cx=\"38100\"" in drawing # 4px * 9525
    check "cx=\"100000\"" in drawing # explicit EMU wins
    let drels = bytesToStr(
      arch.readEntry("xl/drawings/_rels/drawing1.xml.rels"))
    check "../media/image1.png" in drels
    check "../media/image2.png" in drels
    check "../media/image3.svg" in drels
    let srels = bytesToStr(
      arch.readEntry("xl/worksheets/_rels/sheet1.xml.rels"))
    check "Id=\"rIdD1\"" in srels
    check "../drawings/drawing1.xml" in srels
    let sheetXml = bytesToStr(arch.readEntry("xl/worksheets/sheet1.xml"))
    check "<drawing r:id=\"rIdD1\"/>" in sheetXml
    let cts = bytesToStr(arch.readEntry("[Content_Types].xml"))
    check "Extension=\"png\"" in cts
    check "image/png" in cts
    check "/xl/drawings/drawing1.xml" in cts
    check "drawing+xml" in cts
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getCellValue("Sheet1", "A1") == "x"

  test "addPictureFromFile reads and sniffs":
    let path = getTempDir() / "nimbase-pic-test.png"
    try:
      writeFile(path, bytesToStr(makePng(2, 2)))
      var doc = newXlsxDoc()
      check doc.addPictureFromFile("Sheet1", "B2", path) == 1
      check doc.sheets[0].pictures[0].ext == "png"
      check doc.sheets[0].pictures[0].widthEmu == 19050
    finally:
      try: removeFile(path)
      except OSError: discard

  test "pictures merge into a carried drawing part":
    var w = newZipWriter()
    w.addFile("_rels/.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>""")
    w.addFile("xl/workbook.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Sheet1" sheetId="1" r:id="rId1"/></sheets></workbook>""")
    w.addFile("xl/_rels/workbook.xml.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>""")
    w.addFile("xl/worksheets/sheet1.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>data</t></is></c></row></sheetData><drawing r:id="rId1"/></worksheet>""")
    w.addFile("xl/worksheets/_rels/sheet1.xml.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/drawing" Target="../drawings/drawing1.xml"/></Relationships>""")
    w.addFile("xl/drawings/drawing1.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><xdr:oneCellAnchor><xdr:from><xdr:col>0</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>1</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:from><xdr:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture"><pic:pic xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture"><pic:nvPicPr><pic:cNvPr id="5" name="existing.png"/><pic:cNvPicPr/></pic:nvPicPr><pic:blipFill><a:blip r:embed="rId1"/></pic:blipFill></pic:pic></a:graphicData></xdr:graphic></xdr:oneCellAnchor></xdr:wsDr>""")
    w.addFile("xl/drawings/_rels/drawing1.xml.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="../media/image1.png"/></Relationships>""")
    w.addFile("xl/media/image1.png", strToBytes("oldpng"))
    w.addFile("xl/styles.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><fonts count="1"><font><sz val="11"/><name val="Calibri"/></font></fonts><fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills><borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs><cellXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/></cellXfs></styleSheet>""")
    var doc = openXlsxForEditBytes(w.toBytes())
    check doc.sheets[0].drawingRid == "rId1"
    let png = makePng(2, 2)
    check doc.addPicture("Sheet1", XlsxPicture(bytes: png, cell: "B2")) == 2
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    let drawing = bytesToStr(arch.readEntry("xl/drawings/drawing1.xml"))
    check "existing.png" in drawing # carried anchor untouched
    check "image2.png" in drawing # new anchor appended
    check "id=\"6\"" in drawing # cNvPr id past carried max
    let drels = bytesToStr(
      arch.readEntry("xl/drawings/_rels/drawing1.xml.rels"))
    check "Id=\"rId1\"" in drels
    check "../media/image1.png" in drels
    check "../media/image2.png" in drels
    check arch.readEntry("xl/media/image2.png") == png
    check arch.readEntry("xl/media/image1.png") == strToBytes("oldpng")
    let sheetXml = bytesToStr(arch.readEntry("xl/worksheets/sheet1.xml"))
    check "<drawing r:id=\"rId1\"/>" in sheetXml
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getCellValue("Sheet1", "A1") == "data"

suite "xlsx writer W4e comments":
  test "addComment emits comments part, VML, rels, overrides":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "B2", "value")
    check doc.addComment("Sheet1", "B2", XlsxComment(author: "Alice",
      text: "Looks good")) == 0
    check doc.addComment("Sheet1", "C3", XlsxComment(author: "Bob",
      text: "Check totals", widthPt: 144.0, heightPt: 75.0)) == 1
    expect XlsxError:
      discard doc.addComment("Sheet1", "B2", XlsxComment(author: "X",
        text: ""))
    expect XlsxError:
      discard doc.addComment("Sheet1", "bogus", XlsxComment(author: "X",
        text: "hi"))
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    let commentsXml = bytesToStr(arch.readEntry("xl/comments/comment1.xml"))
    check "<author>Alice</author>" in commentsXml
    check "<author>Bob</author>" in commentsXml
    check "ref=\"B2\"" in commentsXml
    check "authorId=\"1\"" in commentsXml
    check "Check totals" in commentsXml
    let vml = bytesToStr(arch.readEntry("xl/drawings/vmlDrawing1.vml"))
    check "_x0000_t202" in vml
    check "ObjectType=\"Note\"" in vml
    check "<x:Row>1</x:Row>" in vml
    check "<x:Column>1</x:Column>" in vml
    check "Alice" in vml
    check "visibility:hidden" in vml
    let srels = bytesToStr(
      arch.readEntry("xl/worksheets/_rels/sheet1.xml.rels"))
    check "/comments" in srels
    check "../comments/comment1.xml" in srels
    check "/vmlDrawing" in srels
    check "../drawings/vmlDrawing1.vml" in srels
    let sheetXml = bytesToStr(arch.readEntry("xl/worksheets/sheet1.xml"))
    check "<legacyDrawing r:id=\"rIdV1\"/>" in sheetXml
    let cts = bytesToStr(arch.readEntry("[Content_Types].xml"))
    check "/xl/comments/comment1.xml" in cts
    check "comments+xml" in cts
    check "/xl/drawings/vmlDrawing1.vml" in cts
    check "vmlDrawing" in cts
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let cmts = f.getComments("Sheet1")
    check cmts.len == 2
    check cmts[0].`ref` == "B2"
    check cmts[0].author == "Alice"
    check cmts[0].text == "Looks good"
    check cmts[1].author == "Bob"
    check cmts[1].text == "Check totals"
    # removeComment drops authored entries only.
    check doc.removeComment("Sheet1", "C3") == 1
    expect XlsxError:
      discard doc.removeComment("Sheet1", "C3")
    let g = openXlsxBytes(doc.saveXlsxBytes())
    defer: g.closeXlsx()
    check g.getComments("Sheet1").len == 1

  test "comments merge into carried comments and VML parts":
    var w = newZipWriter()
    w.addFile("_rels/.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>""")
    w.addFile("xl/workbook.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Sheet1" sheetId="1" r:id="rId1"/></sheets></workbook>""")
    w.addFile("xl/_rels/workbook.xml.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>""")
    w.addFile("xl/worksheets/sheet1.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheetData><row r="2"><c r="B2" t="inlineStr"><is><t>v</t></is></c></row></sheetData><legacyDrawing r:id="rIdV1"/></worksheet>""")
    w.addFile("xl/worksheets/_rels/sheet1.xml.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rIdV1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/vmlDrawing" Target="../drawings/vmlDrawing1.vml"/><Relationship Id="rIdC1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/comments" Target="../comments/comment1.xml"/></Relationships>""")
    w.addFile("xl/styles.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><fonts count="1"><font><sz val="11"/><name val="Calibri"/></font></fonts><fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills><borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs><cellXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/></cellXfs></styleSheet>""")
    w.addFile("xl/comments/comment1.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<comments xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><authors><author>Carol</author></authors><commentList><comment ref="B2" authorId="0"><text><t>existing note</t></text></comment></commentList></comments>""")
    w.addFile("xl/drawings/vmlDrawing1.vml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<xml xmlns:v="urn:schemas-microsoft-com:vml" xmlns:o="urn:schemas-microsoft-com:office:office" xmlns:x="urn:schemas-microsoft-com:office:excel"><o:shapelayout v:ext="edit"><o:idmap v:ext="edit" data="1"/></o:shapelayout><v:shapetype id="_x0000_t202"><v:stroke joinstyle="miter"/></v:shapetype><v:shape id="_x0000_s1026" type="#_x0000_t202" style="position:absolute;visibility:hidden"><v:textbox><div>Carol: existing note</div></v:textbox><v:clientData ObjectType="Note"><x:Row>1</x:Row><x:Column>1</x:Column></v:clientData></v:shape></xml>""")
    var doc = openXlsxForEditBytes(w.toBytes())
    let f0 = openXlsxBytes(w.toBytes())
    defer: f0.closeXlsx()
    check f0.getComments("Sheet1").len == 1
    check f0.getComments("Sheet1")[0].author == "Carol"
    discard doc.addComment("Sheet1", "C3", XlsxComment(author: "Dave",
      text: "new note"))
    discard doc.addComment("Sheet1", "D4", XlsxComment(author: "Carol",
      text: "second note"))
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    let commentsXml = bytesToStr(arch.readEntry("xl/comments/comment1.xml"))
    check "<author>Carol</author>" in commentsXml
    check "<author>Dave</author>" in commentsXml
    check "existing note" in commentsXml
    check "new note" in commentsXml
    check "second note" in commentsXml
    let vml = bytesToStr(arch.readEntry("xl/drawings/vmlDrawing1.vml"))
    check "Carol: existing note" in vml
    check "Dave" in vml
    check "_x0000_s1027" in vml # ids continue past carried max
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let cmts = f.getComments("Sheet1")
    check cmts.len == 3
    check cmts[0].author == "Carol"
    check cmts[0].text == "existing note"
    check cmts[1].author == "Dave"
    check cmts[2].author == "Carol" # deduped to carried authorId 0
    check cmts[2].authorId == 0
    let sheetXml = bytesToStr(arch.readEntry("xl/worksheets/sheet1.xml"))
    check "<legacyDrawing r:id=\"rIdV1\"/>" in sheetXml

suite "xlsx writer W4f rich text":
  test "setCellRichText authors runs that round-trip":
    let red = Color(r: 1.0, g: 0.0, b: 0.0, a: 1.0, format: cfHex,
      valid: true)
    var doc = newXlsxDoc()
    doc.setCellRichText("Sheet1", "A1", @[
      XlsxRichRun(text: "Hello "),
      XlsxRichRun(text: "World", hasFont: true,
        font: XlsxFont(name: "Calibri", size: 14.0, bold: true,
          color: red, colorSpec: rgbColorSpec("FFFF0000"))),
      XlsxRichRun(text: " again", hasFont: true,
        font: XlsxFont(italic: true))])
    expect XlsxError:
      doc.setCellRichText("Sheet1", "A2", @[])
    expect XlsxError:
      doc.setCellRichText("Sheet1", "A2", @[XlsxRichRun(text: "")])
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    let sst = bytesToStr(arch.readEntry("xl/sharedStrings.xml"))
    check "<rPr>" in sst
    check "<b/>" in sst
    check "FFFF0000" in sst
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getCellValue("Sheet1", "A1") == "Hello World again"
    let runs = f.getCellRichText("Sheet1", "A1")
    check runs.len == 3
    check runs[0].text == "Hello "
    check not runs[0].hasFont
    check runs[1].text == "World"
    check runs[1].font.bold
    check runs[1].font.size == 14.0
    let c = runs[1].font.color.toRgb()
    check (c.r, c.g, c.b) == (255, 0, 0)
    check runs[2].font.italic

  test "rich shared and inline runs survive open-edit":
    var doc = openXlsxForEdit("tests/fixtures/xlsx/richtext_basic.xlsx")
    doc.setCellStr("Sheet1", "Z9", "edited")
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let runs = f.getCellRichText("Sheet1", "A1")
    check runs.len == 3
    check runs[0].text == "plain"
    check not runs[0].hasFont
    check runs[1].text == "Bold"
    check runs[1].font.bold
    check runs[1].font.size == 14.0
    check runs[1].font.name == "Calibri"
    let c = runs[1].font.color.toRgb()
    check (c.r, c.g, c.b) == (255, 0, 0)
    check runs[2].text == "super"
    check runs[2].font.italic
    check runs[2].font.vertAlign == "superscript"
    check f.getCellValue("Sheet1", "A1") == "plainBoldsuper"
    let extras = f.getCellRichText("Sheet1", "A4")
    check extras.len == 1
    check extras[0].font.underline == "single"
    check extras[0].font.charset == 134
    check extras[0].font.family == 2
    check extras[0].font.scheme == "minor"
    check extras[0].font.outline and extras[0].font.shadow
    check extras[0].font.condense and extras[0].font.extend
    let inl = f.getCellRichText("Sheet1", "B5")
    check inl.len == 2
    check inl[0].text == "Inline bold"
    check inl[0].font.bold
    check inl[0].font.size == 12.0
    check inl[1].text == " tail"
    check f.getCellValue("Sheet1", "B5") == "Inline bold tail"
    check f.getCellValue("Sheet1", "Z9") == "edited"

  test "theme run color specs survive open-edit":
    var doc = openXlsxForEdit("tests/fixtures/xlsx/richtext_colortheme.xlsx")
    let f = openXlsxBytes(doc.saveXlsxBytes())
    defer: f.closeXlsx()
    let run = f.getCellRichText("Sheet1", "A1")[0]
    check run.font.colorSpec.kind == "theme"
    check run.font.colorSpec.theme == 4
    check run.font.colorSpec.tint == 0.5
    let c = run.font.color.toRgb()
    check (c.r, c.g, c.b) == (0xA2, 0xB8, 0xE2)

suite "xlsx writer W4g insert/delete":
  test "insertRows shifts cells, formulas, merges, defined names":
    var doc = newXlsxDoc()
    doc.addSheet("Second")
    doc.setCellNum("Sheet1", "A1", 10.0)
    doc.setCellNum("Sheet1", "B2", 5.0)
    doc.setCellFormulaValue("Sheet1", "A3", "A1+B$2+$B2", 15.0)
    doc.setCellNum("Second", "B1", 7.0)
    doc.setCellFormulaValue("Second", "A1", "Sheet1!A3+B1", 0.0)
    doc.addDefinedName("MyRef", "Sheet1!$A$3")
    doc.addMerge("Sheet1", "A5:B6")
    doc.addMerge("Sheet1", "D1:E4")
    doc.insertRows("Sheet1", 2, 1)
    let f = openXlsxBytes(doc.saveXlsxBytes())
    defer: f.closeXlsx()
    check f.getCellValue("Sheet1", "A1") == "10"
    check f.getCellValue("Sheet1", "B3") == "5"
    check f.getCellFormula("Sheet1", "A4") == "A1+B$3+$B3"
    check f.getCellFormula("Second", "A1") == "Sheet1!A4+B1"
    check f.isMerged("Sheet1", "B7")
    check f.isMerged("Sheet1", "E5") # spanning merge expanded
    let names = f.getDefinedNames()
    check names.len == 1
    check names[0].refersTo == "Sheet1!$A$4"

  test "deleteRows drops band, shrinks ranges, refs become #REF!":
    var doc = newXlsxDoc()
    doc.setCellNum("Sheet1", "A1", 1.0)
    doc.setCellNum("Sheet1", "A2", 2.0)
    doc.setCellNum("Sheet1", "A3", 3.0)
    doc.setCellFormulaValue("Sheet1", "A4", "A1+A2", 4.0)
    doc.setCellFormulaValue("Sheet1", "A5", "SUM(A1:A4)", 10.0)
    doc.addMerge("Sheet1", "C1:D4")
    doc.addMerge("Sheet1", "F2:G2")
    doc.deleteRows("Sheet1", 2, 1)
    let f = openXlsxBytes(doc.saveXlsxBytes())
    defer: f.closeXlsx()
    check f.getCellValue("Sheet1", "A1") == "1"
    check f.getCellValue("Sheet1", "A2") == "3" # old A3 shifted up
    check f.getCellFormula("Sheet1", "A3") == "A1+#REF!"
    check f.getCellFormula("Sheet1", "A4") == "SUM(A1:A3)"
    check f.isMerged("Sheet1", "D3")
    check not f.isMerged("Sheet1", "D4")
    check f.getMergeCells("Sheet1").len == 1

  test "insertCols and deleteCols shift cells and formulas":
    var doc = newXlsxDoc()
    doc.setCellNum("Sheet1", "C1", 9.0)
    doc.setCellFormulaValue("Sheet1", "D1", "B1+C1", 9.0)
    doc.insertCols("Sheet1", 2, 1)
    let f = openXlsxBytes(doc.saveXlsxBytes())
    defer: f.closeXlsx()
    check f.getCellValue("Sheet1", "D1") == "9"
    check f.getCellFormula("Sheet1", "E1") == "C1+D1"
    var doc2 = newXlsxDoc()
    doc2.setCellNum("Sheet1", "C1", 9.0)
    doc2.deleteCols("Sheet1", 2, 1)
    let g = openXlsxBytes(doc2.saveXlsxBytes())
    defer: g.closeXlsx()
    check g.getCellValue("Sheet1", "B1") == "9"
    check g.getCellValue("Sheet1", "C1") == ""

  test "insert/delete validation fails loudly":
    var doc = newXlsxDoc()
    doc.setCellInt("Sheet1", "A1", 1)
    expect XlsxError:
      doc.insertRows("Sheet1", 0, 1)
    expect XlsxError:
      doc.insertRows("Sheet1", 1, 0)
    expect XlsxError:
      doc.deleteRows("Sheet1", XlsxMaxRows, 2)
    expect XlsxError:
      doc.insertRows("Nope", 1, 1)
    var big = newXlsxDoc()
    big.setCellInt("Sheet1", "A1048576", 1)
    expect XlsxError:
      big.insertRows("Sheet1", 1, 1) # would push past the grid
    var chart = newXlsxDoc()
    chart.sheets[0].isChartSheet = true
    expect XlsxError:
      chart.insertRows("Sheet1", 1, 1)

  test "CF sqref and hyperlink refs shift with rows":
    var doc = newXlsxDoc()
    doc.setCellNum("Sheet1", "A3", 1.0)
    doc.setCellStr("Sheet1", "A4", "link")
    let dxf = doc.newConditionalStyle(XlsxCellStyle(numFmtCode: "0.00"))
    doc.addConditionalFormat("Sheet1", "A3:A5", @[
      XlsxCfRule(cfType: "cellIs", dxfId: dxf, operator: "greaterThan",
        formulas: @["0"])])
    doc.addHyperlink("Sheet1", "A4", "https://example.com")
    doc.insertRows("Sheet1", 2, 1)
    let f = openXlsxBytes(doc.saveXlsxBytes())
    defer: f.closeXlsx()
    check f.getConditionalFormats("Sheet1")[0].sqref == "A4:A6"
    let (found, _) = f.getCellHyperlink("Sheet1", "A5")
    check found
    check f.getCellValue("Sheet1", "A4") == "1"

suite "xlsx writer W4h threaded comments":
  test "addThreadedComment emits persons, threaded part, rels":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "B2", "value")
    discard doc.addThreadedComment("Sheet1", "B2", XlsxThreadedComment(
      author: "Alice", text: "hello thread"))
    discard doc.addThreadedComment("Sheet1", "C3", XlsxThreadedComment(
      author: "Bob", text: "reply here", done: true))
    discard doc.addThreadedComment("Sheet1", "D4", XlsxThreadedComment(
      author: "Alice", text: "second note"))
    check doc.persons.len == 2 # Alice deduped, Bob created
    expect XlsxError:
      discard doc.addThreadedComment("Sheet1", "B2",
        XlsxThreadedComment(author: "X", text: ""))
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    let personsXml = bytesToStr(arch.readEntry("xl/persons/person.xml"))
    check "displayName=\"Alice\"" in personsXml
    check "displayName=\"Bob\"" in personsXml
    let threadedXml = bytesToStr(
      arch.readEntry("xl/threadedComments/threadedComment1.xml"))
    check "ref=\"B2\"" in threadedXml
    check "hello thread" in threadedXml
    check "personId=\"{\"" notin threadedXml # sanity: ids are GUID-shaped
    check "personId=\"{" in threadedXml
    check "done=\"1\"" in threadedXml
    let srels = bytesToStr(
      arch.readEntry("xl/worksheets/_rels/sheet1.xml.rels"))
    check "../threadedComments/threadedComment1.xml" in srels
    let wbRels = bytesToStr(arch.readEntry("xl/_rels/workbook.xml.rels"))
    check "persons/person.xml" in wbRels
    check "/person\"" in wbRels or "/person<" in wbRels or
      "relationships/person" in wbRels
    let cts = bytesToStr(arch.readEntry("[Content_Types].xml"))
    check "/xl/threadedComments/threadedComment1.xml" in cts
    check "threadedComment+xml" in cts
    check "/xl/persons/person.xml" in cts
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let tc = f.getThreadedComments("Sheet1")
    check tc.len == 3
    check tc[0].`ref` == "B2"
    check tc[0].author == "Alice"
    check tc[0].text == "hello thread"
    check not tc[0].done
    check tc[1].author == "Bob"
    check tc[1].done
    check tc[2].author == "Alice"
    check tc[2].personId == tc[0].personId

  test "threaded comments merge into carried persons/threaded parts":
    var w = newZipWriter()
    w.addFile("_rels/.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>""")
    w.addFile("xl/workbook.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Sheet1" sheetId="1" r:id="rId1"/></sheets></workbook>""")
    w.addFile("xl/_rels/workbook.xml.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId9" Type="http://schemas.microsoft.com/office/2017/10/relationships/person" Target="persons/person.xml"/></Relationships>""")
    w.addFile("xl/worksheets/sheet1.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheetData><row r="2"><c r="B2" t="inlineStr"><is><t>v</t></is></c></row></sheetData></worksheet>""")
    w.addFile("xl/worksheets/_rels/sheet1.xml.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.microsoft.com/office/2017/10/relationships/threadedComment" Target="../threadedComments/threadedComment1.xml"/></Relationships>""")
    w.addFile("xl/threadedComments/threadedComment1.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<ThreadedComments xmlns="http://schemas.microsoft.com/office/spreadsheetml/2018/threadedcomments"><threadedComment ref="B2" id="{22222222-2222-2222-2222-222222222222}" personId="{11111111-1111-1111-1111-111111111111}"><text>existing thread</text></threadedComment></ThreadedComments>""")
    w.addFile("xl/persons/person.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<personList xmlns="http://schemas.microsoft.com/office/spreadsheetml/2018/threadedcomments"><person displayName="Carol" id="{11111111-1111-1111-1111-111111111111}" userId="carol@x"/></personList>""")
    let f0 = openXlsxBytes(w.toBytes())
    defer: f0.closeXlsx()
    check f0.getThreadedComments("Sheet1").len == 1
    check f0.getThreadedComments("Sheet1")[0].author == "Carol"
    check f0.getPersons().len == 1
    var doc = openXlsxForEditBytes(w.toBytes())
    check doc.persons.len == 1
    discard doc.addThreadedComment("Sheet1", "C3",
      XlsxThreadedComment(author: "Dave", text: "reply"))
    discard doc.addThreadedComment("Sheet1", "D4",
      XlsxThreadedComment(author: "Carol", text: "follow up", done: true))
    check doc.persons.len == 2 # Carol deduped, Dave created
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    let threadedXml = bytesToStr(
      arch.readEntry("xl/threadedComments/threadedComment1.xml"))
    check "existing thread" in threadedXml
    check "reply" in threadedXml
    check "follow up" in threadedXml
    let personsXml = bytesToStr(arch.readEntry("xl/persons/person.xml"))
    check "displayName=\"Carol\"" in personsXml
    check "displayName=\"Dave\"" in personsXml
    check "carol@x" in personsXml # carried userId preserved
    let srels = bytesToStr(
      arch.readEntry("xl/worksheets/_rels/sheet1.xml.rels"))
    check srels.split("relationships/threadedComment").len - 1 == 1
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let tc = f.getThreadedComments("Sheet1")
    check tc.len == 3
    check tc[0].author == "Carol"
    check tc[0].text == "existing thread"
    check tc[1].author == "Dave"
    check tc[2].author == "Carol"
    check tc[2].done
    check tc[2].personId == "{11111111-1111-1111-1111-111111111111}"

  test "preserved extLst gains root namespace declarations":
    var doc = newXlsxDoc()
    doc.setCellInt("Sheet1", "A1", 1)
    doc.sheets[0].preserved.add XlsxPreservedElement(tag: "extLst",
      xml: "<extLst><ext uri=\"{05C77245-D1A6-4052-BA90-BEAB8FBC5F6F}\">" &
        "<x14:sparklineGroups xmlns:x14=\"http://schemas.microsoft.com/" &
        "office/spreadsheetml/2009/9/main\"/></ext></extLst>")
    let arch = openZipBytes(doc.saveXlsxBytes())
    let xml = bytesToStr(arch.readEntry("xl/worksheets/sheet1.xml"))
    check "xmlns:x14" in xml
    check "sparklineGroups" in xml

suite "xlsx writer W4i sparklines":
  test "addSparklineGroup emits extLst and round-trips":
    var doc = newXlsxDoc()
    for i in 1 .. 5:
      doc.setCellNum("Sheet1", "A" & $i, float(i))
    doc.addSparklineGroup("Sheet1", XlsxSparklineGroup(
      sparkType: "line", markers: true, high: true,
      manualMax: 10.0, hasManualMax: true,
      seriesColor: rgbColorSpec("FF0000"),
      sparklines: @[XlsxSparkline(dataRef: "Sheet1!A1:A5", sqref: "B1")]))
    expect XlsxError:
      doc.addSparklineGroup("Sheet1", XlsxSparklineGroup(sparkType: "line"))
    expect XlsxError:
      doc.addSparklineGroup("Sheet1", XlsxSparklineGroup(sparkType: "bogus",
        sparklines: @[XlsxSparkline(dataRef: "A1:A2", sqref: "B1")]))
    expect XlsxError:
      doc.addSparklineGroup("Sheet1", XlsxSparklineGroup(
        sparklines: @[XlsxSparkline(dataRef: "bogus", sqref: "B1")]))
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    let xml = bytesToStr(arch.readEntry("xl/worksheets/sheet1.xml"))
    check "xmlns:x14" in xml
    check "sparklineGroups" in xml
    check "Sheet1!A1:A5" in xml
    check "manualMax=\"10.0\"" in xml or "manualMax=\"10\"" in xml
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let groups = f.getSparklines("Sheet1")
    check groups.len == 1
    check groups[0].sparkType == "line"
    check groups[0].markers
    check groups[0].high
    check groups[0].hasManualMax
    check groups[0].manualMax == 10.0
    check groups[0].seriesColor.kind == "rgb"
    check groups[0].seriesColor.rgb == "FF0000"
    check groups[0].sparklines[0].dataRef == "Sheet1!A1:A5"
    check groups[0].sparklines[0].sqref == "B1"
    check f.getCellValue("Sheet1", "A3") == "3"

  test "authored groups merge into carried sparkline ext":
    var w = newZipWriter()
    w.addFile("_rels/.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>""")
    w.addFile("xl/workbook.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Sheet1" sheetId="1" r:id="rId1"/></sheets></workbook>""")
    w.addFile("xl/_rels/workbook.xml.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>""")
    w.addFile("xl/worksheets/sheet1.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:x14="http://schemas.microsoft.com/office/spreadsheetml/2009/9/main"><sheetData><row r="1"><c r="A1"><v>1</v></c></row></sheetData><extLst><ext uri="{05C77245-D1A6-4052-BA90-BEAB8FBC5F6F}" xmlns:x14="http://schemas.microsoft.com/office/spreadsheetml/2009/9/main" xmlns:xm="http://schemas.microsoft.com/office/excel/2006/main"><x14:sparklineGroups><x14:sparklineGroup type="line"><x14:sparklines><x14:sparkline><xm:f>Sheet1!A1:A3</xm:f><xm:sqref>C1</xm:sqref></x14:sparkline></x14:sparklines></x14:sparklineGroup></x14:sparklineGroups></ext></extLst></worksheet>""")
    let f0 = openXlsxBytes(w.toBytes())
    defer: f0.closeXlsx()
    check f0.getSparklines("Sheet1").len == 1
    check f0.getSparklines("Sheet1")[0].sparkType == "line"
    var doc = openXlsxForEditBytes(w.toBytes())
    doc.addSparklineGroup("Sheet1", XlsxSparklineGroup(sparkType: "col",
      sparklines: @[XlsxSparkline(dataRef: "Sheet1!A1:A3", sqref: "C2")]))
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    let xml = bytesToStr(arch.readEntry("xl/worksheets/sheet1.xml"))
    check xml.split("<extLst").len - 1 == 1 # merged, not duplicated
    check "type=\"line\"" in xml
    check "type=\"col\"" in xml
    check "xmlns:x14" in xml
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let groups = f.getSparklines("Sheet1")
    check groups.len == 2
    check groups[0].sparkType == "line"
    check groups[0].sparklines[0].sqref == "C1"
    check groups[1].sparkType == "col"
    check groups[1].sparklines[0].sqref == "C2"

suite "xlsx writer W4j pivots":
  test "addPivotTable emits cache, records, table, rels, overrides":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "Region")
    doc.setCellStr("Sheet1", "B1", "Qty")
    doc.setCellStr("Sheet1", "C1", "Price")
    doc.setCellStr("Sheet1", "A2", "East")
    doc.setCellNum("Sheet1", "B2", 3.0)
    doc.setCellNum("Sheet1", "C2", 2.5)
    doc.setCellStr("Sheet1", "A3", "West")
    doc.setCellNum("Sheet1", "B3", 5.0)
    doc.setCellNum("Sheet1", "C3", 4.0)
    let cacheId = doc.addPivotTable("Sheet1", XlsxPivotOptions(
      dataRange: "A1:C3", pivotRange: "E1:F3", name: "Summary",
      rowFields: @["Region"],
      dataFields: @[XlsxPivotDataField(field: "Qty")]))
    check cacheId == 0
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    let defXml = bytesToStr(
      arch.readEntry("xl/pivotCache/pivotCacheDefinition1.xml"))
    check "recordCount=\"2\"" in defXml
    check "refreshOnLoad=\"1\"" in defXml
    check "name=\"Region\"" in defXml
    check "v=\"East\"" in defXml
    check "v=\"West\"" in defXml
    let recXml = bytesToStr(
      arch.readEntry("xl/pivotCache/pivotCacheRecords1.xml"))
    check "<x v=\"0\"/>" in recXml or "<x v=\"0\"></x>" in recXml or
      "v=\"0\"" in recXml
    let tableXml = bytesToStr(arch.readEntry("xl/pivotTables/pivotTable1.xml"))
    check "name=\"Summary\"" in tableXml
    check "cacheId=\"0\"" in tableXml
    check "ref=\"E1:F3\"" in tableXml
    check "firstHeaderRow=\"1\"" in tableXml
    check "axis=\"axisRow\"" in tableXml
    check "subtotal=\"sum\"" in tableXml
    check "Sum of Qty" in tableXml
    check "PivotStyleLight9" in tableXml
    let wbXml = bytesToStr(arch.readEntry("xl/workbook.xml"))
    check "pivotCaches" in wbXml
    check "cacheId=\"0\"" in wbXml
    let wbRels = bytesToStr(arch.readEntry("xl/_rels/workbook.xml.rels"))
    check "pivotCacheDefinition1.xml" in wbRels
    let srels = bytesToStr(
      arch.readEntry("xl/worksheets/_rels/sheet1.xml.rels"))
    check "../pivotTables/pivotTable1.xml" in srels
    check "/pivotTable\"" in srels or "relationships/pivotTable" in srels
    let drels = bytesToStr(
      arch.readEntry("xl/pivotCache/_rels/pivotCacheDefinition1.xml.rels"))
    check "pivotCacheRecords1.xml" in drels
    let cts = bytesToStr(arch.readEntry("[Content_Types].xml"))
    check "pivotCacheDefinition+xml" in cts
    check "pivotCacheRecords+xml" in cts
    check "pivotTable+xml" in cts
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.pivotCaches.len == 1
    check f.pivotCaches[0].cacheId == 0
    check f.getCellValue("Sheet1", "A2") == "East"

  test "addPivotTable validation and numbering":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "Region")
    doc.setCellStr("Sheet1", "B1", "Qty")
    doc.setCellStr("Sheet1", "A2", "East")
    doc.setCellStr("Sheet1", "B2", "many") # non-numeric measure
    expect XlsxError: # sum over strings
      discard doc.addPivotTable("Sheet1", XlsxPivotOptions(
        dataRange: "A1:B2", pivotRange: "D1:E2",
        rowFields: @["Region"],
        dataFields: @[XlsxPivotDataField(field: "Region")]))
    expect XlsxError: # unknown field
      discard doc.addPivotTable("Sheet1", XlsxPivotOptions(
        dataRange: "A1:B2", pivotRange: "D1:E2",
        rowFields: @["Nope"],
        dataFields: @[XlsxPivotDataField(field: "Qty", subtotal: "count")]))
    expect XlsxError: # overlap with data range
      discard doc.addPivotTable("Sheet1", XlsxPivotOptions(
        dataRange: "A1:B2", pivotRange: "A1:B2",
        rowFields: @["Region"],
        dataFields: @[XlsxPivotDataField(field: "Qty", subtotal: "count")]))
    expect XlsxError: # field used twice
      discard doc.addPivotTable("Sheet1", XlsxPivotOptions(
        dataRange: "A1:B2", pivotRange: "D1:E2",
        rowFields: @["Region"],
        dataFields: @[XlsxPivotDataField(field: "Region",
          subtotal: "count")]))
    # Numbering skips carried cache parts and ids.
    doc.rawParts["xl/pivotCache/pivotCacheDefinition1.xml"] =
      strToBytes("<carried/>")
    doc.pivotCaches.add XlsxPivotCache(cacheId: 0, rid: "rIdCarried")
    doc.hasPivotCaches = true
    let cid = doc.addPivotTable("Sheet1", XlsxPivotOptions(
      dataRange: "A1:B2", pivotRange: "D1:E2",
      rowFields: @["Region"],
      dataFields: @[XlsxPivotDataField(field: "Qty", subtotal: "count")]))
    check cid == 1
    check doc.sheets[0].pivots[0].defNum == 2
    check doc.sheets[0].pivots[0].name == "PivotTable1"
    let arch = openZipBytes(doc.saveXlsxBytes())
    check arch.findEntry("xl/pivotCache/pivotCacheDefinition2.xml") >= 0
    check arch.readEntry("xl/pivotCache/pivotCacheDefinition1.xml") ==
      strToBytes("<carried/>")
    # removePivotTable drops the authored pivot.
    check doc.removePivotTable("Sheet1", "PivotTable1") == 1
    expect XlsxError:
      discard doc.removePivotTable("Sheet1", "PivotTable1")

suite "xlsx writer W4k calcChain":
  test "chain filters edited cells and drops on structural edits":
    var w = newZipWriter()
    w.addFile("_rels/.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>""")
    w.addFile("xl/workbook.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Sheet1" sheetId="1" r:id="rId1"/><sheet name="Second" sheetId="2" r:id="rId2"/></sheets><calcPr calcId="124519"/></workbook>""")
    w.addFile("xl/_rels/workbook.xml.rels", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/></Relationships>""")
    w.addFile("xl/worksheets/sheet1.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>v1</t></is></c><c r="B1"><f>A1+1</f><v>2</v></c></row></sheetData></worksheet>""")
    w.addFile("xl/worksheets/sheet2.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>w</t></is></c></row></sheetData></worksheet>""")
    w.addFile("xl/calcChain.xml", """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<calcChain xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><c r="A1" i="1"/><c r="B1" i="1" l="1"/><c r="A1" i="2"/></calcChain>""")
    let src = w.toBytes()
    # Untouched round trip keeps every entry.
    var ed1 = openXlsxForEditBytes(src)
    let img1 = ed1.saveXlsxBytes()
    let arch1 = openZipBytes(img1)
    let chain1 = bytesToStr(arch1.readEntry("xl/calcChain.xml"))
    check "r=\"A1\" i=\"1\"" in chain1
    check "r=\"B1\" i=\"1\"" in chain1
    check "r=\"A1\" i=\"2\"" in chain1
    check "l=\"1\"" in chain1
    check "calcChain+xml" in bytesToStr(arch1.readEntry("[Content_Types].xml"))
    let f1 = openXlsxBytes(img1)
    defer: f1.closeXlsx()
    check f1.hasCalcChain
    check f1.calcChain.len == 3
    check f1.calcChain[1].l
    f1.closeXlsx()
    # Editing Sheet1!A1 filters only its entry.
    var ed2 = openXlsxForEditBytes(src)
    ed2.setCellInt("Sheet1", "A1", 99)
    ed2.clearCell("Second", "A1")
    let arch2 = openZipBytes(ed2.saveXlsxBytes())
    let chain2 = bytesToStr(arch2.readEntry("xl/calcChain.xml"))
    check "r=\"B1\" i=\"1\"" in chain2
    check "r=\"A1\" i=\"1\"" notin chain2
    check "r=\"A1\" i=\"2\"" notin chain2
    # Structural edits drop the chain and force fullCalcOnLoad.
    var ed3 = openXlsxForEditBytes(src)
    ed3.insertRows("Sheet1", 1, 1)
    let img3 = ed3.saveXlsxBytes()
    let arch3 = openZipBytes(img3)
    check arch3.findEntry("xl/calcChain.xml") < 0
    check "fullCalcOnLoad=\"1\"" in bytesToStr(
      arch3.readEntry("xl/workbook.xml"))

suite "xlsx writer W4l charts":
  test "addChart emits chart part, drawing anchor, rels, override":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "Cat")
    doc.setCellStr("Sheet1", "B1", "Sales")
    doc.setCellStr("Sheet1", "A2", "Q1")
    doc.setCellNum("Sheet1", "B2", 10.0)
    doc.setCellStr("Sheet1", "A3", "Q2")
    doc.setCellNum("Sheet1", "B3", 20.0)
    doc.setCellStr("Sheet1", "A4", "Q3")
    doc.setCellNum("Sheet1", "B4", 15.0)
    check doc.addChart("Sheet1", XlsxChart(chartType: "line",
      title: "Sales by quarter", dataRange: "A1:B4",
      fromCell: "D1", toCell: "L10", style: 2)) == 1
    expect XlsxError:
      discard doc.addChart("Sheet1", XlsxChart(chartType: "bogus",
        dataRange: "A1:B4", fromCell: "D1", toCell: "L10"))
    expect XlsxError: # string values are not chartable measures
      doc.setCellStr("Sheet1", "B5", "text")
      discard doc.addChart("Sheet1", XlsxChart(chartType: "col",
        dataRange: "A1:B5", fromCell: "D1", toCell: "L10"))
    let img = doc.saveXlsxBytes()
    let arch = openZipBytes(img)
    let chartXml = bytesToStr(arch.readEntry("xl/charts/chart1.xml"))
    check "lineChart" in chartXml
    check "Sales by quarter" in chartXml
    check "Sheet1!$B$2:$B$4" in chartXml
    check "Sheet1!$A$2:$A$4" in chartXml
    check "<c:v>Sales</c:v>" in chartXml
    check "<c:v>10</c:v>" in chartXml
    check "<c:style" in chartXml
    check "<c:legend" in chartXml
    let drawing = bytesToStr(arch.readEntry("xl/drawings/drawing1.xml"))
    check "twoCellAnchor" in drawing
    check "<c:chart" in drawing
    check "r:id=\"rId1\"" in drawing
    let drels = bytesToStr(
      arch.readEntry("xl/drawings/_rels/drawing1.xml.rels"))
    check "../charts/chart1.xml" in drels
    check "Id=\"rId1\"" in drels
    let srels = bytesToStr(
      arch.readEntry("xl/worksheets/_rels/sheet1.xml.rels"))
    check "../drawings/drawing1.xml" in srels
    let cts = bytesToStr(arch.readEntry("[Content_Types].xml"))
    check "/xl/charts/chart1.xml" in cts
    check "drawingml.chart+xml" in cts
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getCellValue("Sheet1", "B3") == "20"

  test "chart with picture shares one drawing; col type and legend off":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "Cat")
    doc.setCellStr("Sheet1", "B1", "Val")
    doc.setCellStr("Sheet1", "A2", "x")
    doc.setCellNum("Sheet1", "B2", 1.0)
    discard doc.addPicture("Sheet1", XlsxPicture(bytes: makePng(1, 1),
      cell: "D1"))
    discard doc.addChart("Sheet1", XlsxChart(chartType: "col",
      dataRange: "A1:B2", fromCell: "D5", toCell: "L12",
      hasLegend: true, legend: false))
    let arch = openZipBytes(doc.saveXlsxBytes())
    let drawing = bytesToStr(arch.readEntry("xl/drawings/drawing1.xml"))
    check "oneCellAnchor" in drawing
    check "twoCellAnchor" in drawing
    let chartXml = bytesToStr(arch.readEntry("xl/charts/chart1.xml"))
    check "barChart" in chartXml
    check "val=\"col\"" in chartXml
    check "<c:legend" notin chartXml
    check "autoTitleDeleted" in chartXml
    let drels = bytesToStr(
      arch.readEntry("xl/drawings/_rels/drawing1.xml.rels"))
    check "../media/image1.png" in drels
    check "../charts/chart1.xml" in drels
    check "Id=\"rId2\"" in drels # chart rel continues media numbering

suite "xlsx writer sheet extras":
  test "merges round-trip with anchor values":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "top")
    doc.addMerge("Sheet1", "A1:B2")
    doc.addMerge("Sheet1", "D4:E5")
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.isMerged("Sheet1", "B2")
    check not f.isMerged("Sheet1", "C3")
    check f.getCellValue("Sheet1", "B2") == "top" # anchor redirect
    check f.getSheetDimension("Sheet1") == "A1:E5" # merges grow dimension
    let m = f.getMergeCells("Sheet1")
    check m.len == 2
    check m[0].`ref` == "A1:B2"
    check m[1].`ref` == "D4:E5"

  test "overlapping merges fail loudly":
    var doc = newXlsxDoc()
    doc.addMerge("Sheet1", "A1:B2")
    expect XlsxError:
      doc.addMerge("Sheet1", "B2:C3")
    expect XlsxError:
      doc.addMerge("Sheet1", "bogus")

  test "column widths and visibility round-trip":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "x")
    doc.setColWidth("Sheet1", 1, 3, 20.0)
    doc.setColHidden("Sheet1", 5, 6)
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getColWidth("Sheet1", 1) == 20.0
    check f.getColWidth("Sheet1", 3) == 20.0
    check f.getColWidth("Sheet1", 4) == -1.0
    check not f.getColVisible("Sheet1", 5)
    check f.getColVisible("Sheet1", 4)

  test "row heights and visibility round-trip":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A2", "x")
    doc.setRowHeight("Sheet1", 2, 30.0)
    doc.setRowHidden("Sheet1", 4)
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    check f.getRowHeight("Sheet1", 2) == 30.0
    check f.getRowHeight("Sheet1", 1) == -1.0
    check not f.getRowVisible("Sheet1", 4)
    check f.getRowVisible("Sheet1", 2)

  test "geometry validation fails loudly":
    var doc = newXlsxDoc()
    expect XlsxError:
      doc.setColWidth("Sheet1", 3, 2, 10.0)
    expect XlsxError:
      doc.setColWidth("Sheet1", 1, 1, 0.0)
    expect XlsxError:
      doc.setColWidth("Sheet1", 0, 1, 10.0)
    expect XlsxError:
      doc.setRowHeight("Sheet1", 1, -1.0)
    expect XlsxError:
      doc.setRowHidden("Sheet1", 0)

  test "hyperlinks round-trip, external via rels":
    var doc = newXlsxDoc()
    doc.setCellStr("Sheet1", "A1", "ext")
    doc.setCellStr("Sheet1", "B2", "in")
    doc.addHyperlink("Sheet1", "A1", "https://example.com/?a=1&b=2",
      display = "Example", tooltip = "Open it")
    doc.addHyperlink("Sheet1", "B2:C3", "", location = "Other!A1",
      display = "Jump")
    doc.addSheet("Other")
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let (found, link) = f.getCellHyperlink("Sheet1", "A1")
    check found
    check link.target == "https://example.com/?a=1&b=2"
    check link.display == "Example"
    check link.tooltip == "Open it"
    let (found2, link2) = f.getCellHyperlink("Sheet1", "C3")
    check found2
    check link2.cell == "B2:C3" # stored ref, not the covered cell
    check link2.location == "Other!A1"
    check link2.target == ""
    # External rel part is really there (not inlined).
    let arch = openZipBytes(img)
    check arch.findEntry("xl/worksheets/_rels/sheet1.xml.rels") >= 0

  test "hyperlink validation fails loudly":
    var doc = newXlsxDoc()
    expect XlsxError:
      doc.addHyperlink("Sheet1", "A1", "")
    expect XlsxError:
      doc.addHyperlink("Sheet1", "ZZZ9", "https://example.com")
    expect XlsxError:
      doc.addHyperlink("Nope", "A1", "https://example.com")
    # External target plus internal anchor is allowed (link with fragment).
    doc.addHyperlink("Sheet1", "A1", "https://example.com",
      location = "frag", display = "both")
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let (found, link) = f.getCellHyperlink("Sheet1", "A1")
    check found
    check link.target == "https://example.com"
    check link.location == "frag"

  test "defined names round-trip, scopes preserved":
    var doc = newXlsxDoc()
    doc.addSheet("Second")
    doc.addDefinedName("Shared", "Sheet1!$A$1")
    doc.addDefinedName("Local", "=$B$2", scope = "Second", hidden = true,
      comment = "c")
    expect XlsxError:
      doc.addDefinedName("", "Sheet1!$A$1")
    expect XlsxError:
      doc.addDefinedName("A1", "Sheet1!$A$1") # cell-ref lookalike
    expect XlsxError:
      doc.addDefinedName("Nope", "Sheet1!$A$1", scope = "Missing")
    expect XlsxError:
      doc.addDefinedName("Empty", "")
    let img = doc.saveXlsxBytes()
    let f = openXlsxBytes(img)
    defer: f.closeXlsx()
    let names = f.getDefinedNames()
    check names.len == 2
    check names[0].name == "Shared"
    check names[0].refersTo == "Sheet1!$A$1"
    check names[0].scope == "Workbook"
    check names[1].name == "Local"
    check names[1].scope == "Second"
    check names[1].hidden
    check names[1].comment == "c"

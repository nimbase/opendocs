## Copyright (c) 2026 nimbase (MIT, see LICENSE at repo root).
## Portions derived from excelize (https://github.com/qax-os/excelize,
## commit 0434413, 2026-09-18): Copyright (c) 2016-2026 The excelize
## Authors, Copyright (c) 2011-2017 Geoffrey J. Teale, BSD-3-Clause.
## SPDX-License-Identifier: MIT AND BSD-3-Clause
##
## Spreadsheet writer: owned builder model plus full package assembly.
##
## Behavioral oracle: excelize `cell.go` setters, `sheet.go` `NewFile` /
## `NewSheet`, `merge.go`, `col.go`, hyperlink rels, `templates.go`
## blank-part shapes. Clean-room: edge handling and oracle shapes
## observed, all bytes authored here.
##
## Coverage: W1 fresh build (all five cell types) plus W2 sheet extras
## (merges, column ranges, row geometry, hyperlinks with sheet `.rels`,
## defined names), W3 styles (cellXfs dedupe, builtin + custom number
## formats, always-on minimal theme), and W4 open-edit
## (`openXlsxForEdit` hydrating files into the builder with `rawParts`
## carry-through). W3+ P0 adds gradient emit via
## shading variants, named-style (`cellStyleXfs`/`cellStyles`) carry,
## and border/col/protection/formula-kind emit fidelity. W3+ P1 adds
## raw color specs, gradient authoring, dxfs/conditional formatting,
## data validation, and row/column styles. W3+ P2a adds full
## sheetPr/sheetViews/sheetFormatPr and workbook struct carry.
## W3+ P2b adds the print setup group (options/margins/pageSetup/
## headerFooter/breaks). W3+ P2c adds sheetProtection, autoFilter/
## sortState, drawing/table refs, and inner-XML preserved slots,
## with full schema-order worksheet emission. W3+ P2d adds the
## remaining workbook structs and package-graph (rels/content-types)
## preservation with id-collision-safe merging. W3+ P3 adds edit
## operations (clearCell, removeMerge/Hyperlink, sheet remove/
## rename/reorder). W4a adds chartsheet carry-through on open-edit.
## W4b adds array/dataTable formula preservation and authoring.
## W4c adds table (ListObject) authoring. W4d adds picture authoring
## with carried-drawing merge. W4e adds legacy comment authoring
## with carried comments/VML merge. W4f preserves rich-text runs
## through open-edit and adds `setCellRichText`. W4g adds row/column
## insert/delete with structural reference rewriting. W4h adds
## threaded comments (reader, authoring, persons merge). W4i adds
## sparkline groups (reader, authoring, extLst merge). W4j adds
## minimal pivot table authoring. W4k models the calc chain with
## dirty-cell filtering. W4l adds minimal chart authoring.
##
## Model mirrors `docx/writer`: `XlsxDoc` owns every modeled value,
## `buildPackage` regenerates modeled parts, `rawParts` re-emit
## byte-exact except where superseded (same name, or a per-part `.rels`
## for a regenerated part). Fresh builds carry no raw parts; open-edit
## (W4) populates them. A test-only injection path (`rawParts` is a
## public field) proves the carry-through without waiting for open-edit.
##
## Divergences from excelize, all documented and tested:
## - Duplicate sheet names fail loudly (`XlsxError`). excelize
##   `NewSheet` returns the existing index; a builder silently aliasing
##   two sheets would corrupt the cell map, so this is a deliberate
##   strictness.
## - `sst/count` is the total string-cell reference count (spec-correct).
##   excelize sets `count == uniqueCount` (both unique). The reader
##   ignores both attributes, so either opens everywhere.
## - Dates before the epoch (`serial <= 0`) fail loudly. excelize stores
##   them as RFC3339 strings; silent type-switching in a writer hides
##   caller bugs, so this fails instead (documented in `setCellDate`).
## - NaN/Inf floats store as shared strings ("NaN", "Inf", "-Inf"),
##   matching excelize `SetCellFloat` (which delegates to `SetCellStr`).
## - Minimal theme part ships on every save (same Office palette and
##   minimal `fmtScheme`/`fontScheme` shape as the docx writer). The
##   reader resolves all style colors through the theme (a missing theme
##   means no color at all), so conditional emission would silently drop
##   style colors. Open-edit carries the source theme byte-exact, so
##   theme-indexed colors survive.
## - Open-edit normalizations (all documented in `hydrateCell`): numbers
##   keep stored text verbatim; `t="d"` ISO dates become serials
##   (excelize `getCellDate` parity); bools coerce on `"1"`; rich-text
##   runs preserve (phonetic runs do not); shared formulas flatten to plain
##   formulas with per-cell cached values; array/dataTable formulas
##   keep type/ref on the anchor cell; chartsheets carry verbatim;
##   `xl/calcChain.xml` is modeled and filtered by edited cells
##   (dropped with `fullCalcOnLoad` after structural edits).
## - Zip entry timestamps come from `opendocs/zip` (`now().utc()`), so
##   two saves of the same model differ byte-wise. Round-trip tests
##   compare through the reader, never byte-wise (same as the docx
##   writer).
##
## Heuristics:
## - String cells truncate at 32767 UTF-16 code units (astral plane
##   counts 2), excelize `TotalCellChars` parity. Counting is by UTF-16
##   units, cutting only at rune boundaries.
## - `<t xml:space="preserve">` emits exactly when the value has
##   leading/trailing tab/LF/CR/space (excelize `trimCellValue` parity).
## - Spill is per part: parts larger than
##   `XlsxWriteOpts.spillThresholdBytes` stage through a temp file and
##   are mmap-read (`std/memfiles` + `buffalo/memView`) one at a time at
##   pack time, so peak memory is one large part, not all parts. Small
##   builds never touch disk.

type
  XlsxCellKind* = enum
    ## Stored cell kinds for the builder. W1 covers the five user-facing
    ## types; W4 adds errors so open-edit round-trips files containing
    ## cached formula errors (`t="e"`).
    wckString
    wckNumber
    wckBool
    wckDate
    wckFormula
    wckError

  XlsxWCell* = object
    ## One builder cell. `styleIdx` is reserved for W3 styles; W1 always
    ## writes 0 (the single default xf).
    styleIdx*: int ## `cellXfs` index, 0 = unstyled default
    case kind*: XlsxCellKind
    of wckString:
      strVal*: string
      runs*: seq[XlsxRichRun] ## rich runs, empty = plain string
    of wckNumber: numRaw*: string ## preformatted (`$int` exact, floats 15-digit)
    of wckBool: boolVal*: bool
    of wckDate: dateSerial*: float
    of wckFormula:
      formula*: string
      cachedVal*: string ## "" = no `<v>` (recalc on load)
      cachedIsStr*: bool ## true -> `t="str"`, false -> numeric/no `t`
      cachedKind*: string ## "", "str", "b", "e"; "" derives from cachedIsStr
      ftype*: string ## "", "array", "dataTable" (anchor cells only)
      `ref`*: string ## array/dataTable range as written
      dt2d*: bool ## dataTable two-dimensional flag
      dtr*: bool ## dataTable row-oriented flag
      r1*: string ## dataTable first input cell
      r2*: string ## dataTable second input cell
    of wckError:
      errText*: string ## `t="e"` body (`#DIV/0!`, ...), verbatim

  XlsxRowProps* = object
    ## Per-row attributes beyond height/hidden/style (builder side of
    ## reader `XlsxRow` extras). `outlineLevel` emits only when
    ## `hasOutlineLevel` is set.
    spans*: string
    customHeight*: bool
    outlineLevel*: int
    hasOutlineLevel*: bool
    collapsed*: bool
    thickTop*: bool
    thickBot*: bool
    ph*: bool

  XlsxPicture* = object
    ## Picture authoring input (excelize `AddPictureFromBytes` parity,
    ## anchored one-cell style). `ext` "" sniffs png/jpeg/gif/bmp
    ## magic; `jpg` normalizes to `jpeg`, `tif` to `tiff`.
    ## `widthEmu`/`heightEmu` 0 derive from pixel dimensions at
    ## 9525 EMU/px; formats without a sniffer (svg/emf/...) require
    ## explicit EMU size. Offsets are EMU from the anchor cell corner.
    bytes*: seq[byte]
    ext*: string
    cell*: string ## anchor top-left cell ref
    widthEmu*: int64
    heightEmu*: int64
    offsetXEmu*: int64
    offsetYEmu*: int64
    name*: string ## cNvPr name, "" = image<N>.<ext>
    mediaNum*: int ## assigned in addPicture

  XlsxMediaPart* = object
    ## One authored media part (`xl/media/image<N>.<ext>`).
    num*: int
    ext*: string ## normalized, no dot
    bytes*: seq[byte]

  XlsxComment* = object
    ## Legacy comment authoring input (excelize `Comment` parity).
    ## `widthPt`/`heightPt` 0 default to 108/59.25 (Excelize VML
    ## defaults). `cell` canonicalizes in `addComment`.
    author*: string
    text*: string
    cell*: string
    widthPt*: float
    heightPt*: float

  XlsxPivotDataField* = object
    ## One pivot data field (excelize `PivotTableField` data parity).
    field*: string ## source header name
    name*: string ## "" = auto "<Subtotal> of <field>"
    subtotal*: string ## sum/count/average/min/max/product/countNums/stdDev/stdDevp/var/varp, "" = sum
    numFmtId*: int ## 0 = omit

  XlsxPivotOptions* = object
    ## Pivot authoring options (subset of excelize
    ## `PivotTableOptions`): one cache from a same-sheet range,
    ## row/col/filter/data fields by header name, grand totals flags
    ## (`has*` gates emission), style name ("" = PivotStyleLight9).
    dataRange*: string
    pivotRange*: string ## location incl. header row
    name*: string ## "" = PivotTable<N>
    rowFields*: seq[string]
    colFields*: seq[string]
    filterFields*: seq[string]
    dataFields*: seq[XlsxPivotDataField]
    hasRowGrandTotals*: bool
    rowGrandTotals*: bool
    hasColGrandTotals*: bool
    colGrandTotals*: bool
    styleName*: string

  XlsxPivotTable* = object
    ## One authored pivot table (generated definition/records/table
    ## parts at save; source values read current at save time).
    sheet*: string
    name*: string
    cacheId*: int
    defNum*: int ## pivotCacheDefinition<N> / records<N> number
    tableNum*: int ## pivotTable<N> number
    options*: XlsxPivotOptions ## resolved (canonical ranges)
    headers*: seq[string] ## resolved cache field names in order

  XlsxChart* = object
    ## Chart authoring record (subset of excelize `AddChart`):
    ## range-sourced series with cached values generated at save.
    ## `dataRange` first row = series names, first column =
    ## categories (unless `categoriesRange` overrides), remaining
    ## columns = numeric values.
    chartType*: string ## line, bar, col, area
    title*: string ## "" = no title (autoTitleDeleted)
    dataRange*: string
    categoriesRange*: string ## "" = first column of dataRange
    fromCell*: string ## anchor top-left
    toCell*: string ## anchor bottom-right (required)
    style*: int ## chart style id, 0 = omit element
    hasLegend*: bool
    legend*: bool
    chartNum*: int ## assigned `xl/charts/chart<N>.xml` number

  XlsxTableColumn* = object
    ## One table column name (authoring input; ids assign in order).
    name*: string

  XlsxTable* = object
    ## Table (ListObject) authoring record (excelize `Table` parity).
    ## `name` "" auto-assigns `Table<N>`; `columns` empty derives from
    ## the header row. `partNum`/`tableId` assign in `addTable`.
    name*: string
    `ref`*: string ## range including header (and totals) rows
    styleName*: string ## "" = no name attr (host default style)
    showFirstColumn*: bool
    showLastColumn*: bool
    showColumnStripes*: bool
    hasShowRowStripes*: bool
    showRowStripes*: bool
    hasShowHeaderRow*: bool
    showHeaderRow*: bool
    headerRowCount*: int
    hasHeaderRowCount*: bool
    totalsRowCount*: int
    noAutoFilter*: bool ## suppress the generated `<autoFilter>`
    autoFilterRef*: string ## "" = table ref adjusted for totals
    columns*: seq[XlsxTableColumn]
    partNum*: int ## assigned `xl/tables/table<N>.xml` number
    tableId*: int ## assigned CT_Table id (mirrors partNum)

  XlsxWSheet* = object
    ## Builder sheet: name plus sparse cell map. Key packs a coordinate
    ## as `(row - 1) * XlsxMaxCols + (col - 1)` (fits int64, unique,
    ## sortable). W2 extras (merges, column ranges, row geometry,
    ## hyperlinks) reuse the reader model types so round-trips compare
    ## equal through the reader.
    name*: string
    sheetId*: int
    state*: string ## visible/hidden/veryHidden, "" = visible (omitted)
    isChartSheet*: bool ## chartsheet carried verbatim (no cells)
    chartPart*: string ## source chartsheet part path (carry path)
    cells*: Table[int, XlsxWCell]
    merges*: seq[XlsxMerge]
    cols*: seq[XlsxCol]
    rowHeights*: Table[int, float] ## explicit height by 1-based row
    rowHidden*: Table[int, bool] ## explicit hidden rows
    rowStyleIdxs*: Table[int, int] ## row `s` attr by 1-based row
    rowCustomFormat*: Table[int, bool] ## row `customFormat` by row
    rowProps*: Table[int, XlsxRowProps] ## extra row attrs by row
    hyperlinks*: seq[XlsxHyperlink]
    conditionalFormats*: seq[XlsxConditionalFormatting]
    dataValidations*: seq[XlsxDataValidation]
    pr*: XlsxSheetPr ## `<sheetPr>` properties, valid when hasPr
    hasPr*: bool
    views*: seq[XlsxSheetView] ## `<sheetViews>` in file order
    formatPr*: XlsxSheetFormatPr ## `<sheetFormatPr>` defaults
    printOptions*: XlsxPrintOptions
    hasPrintOptions*: bool
    pageMargins*: XlsxPageMargins
    hasPageMargins*: bool
    pageSetup*: XlsxPageSetup
    hasPageSetup*: bool
    headerFooter*: XlsxHeaderFooter
    hasHeaderFooter*: bool
    rowBreaks*: XlsxBreaks
    hasRowBreaks*: bool
    colBreaks*: XlsxBreaks
    hasColBreaks*: bool
    autoFilter*: XlsxAutoFilter
    hasAutoFilter*: bool
    sortState*: XlsxSortState
    hasSortState*: bool
    sheetProtection*: XlsxSheetProtection
    hasSheetProtection*: bool
    phoneticPr*: XlsxPhoneticPr
    hasPhoneticPr*: bool
    ignoredErrors*: seq[XlsxIgnoredError]
    hasIgnoredErrors*: bool
    drawingRid*: string ## `<drawing r:id>` (rels carried in P2d)
    legacyDrawingRid*: string ## `<legacyDrawing r:id>`
    legacyDrawingHfRid*: string ## `<legacyDrawingHF r:id>`
    pictureRid*: string ## `<picture r:id>` background image
    tableParts*: seq[string] ## `<tableParts>` r:ids
    hasTableParts*: bool
    tables*: seq[XlsxTable] ## authored tables (generated parts)
    pictures*: seq[XlsxPicture] ## authored pictures (generated drawing)
    comments*: seq[XlsxComment] ## authored legacy comments
    threadedComments*: seq[XlsxThreadedComment] ## authored threaded
    sparklines*: seq[XlsxSparklineGroup] ## authored sparkline groups
      ## (carried groups stay in preserved extLst; not re-hydrated)
    pivots*: seq[XlsxPivotTable] ## authored pivots on this sheet
    charts*: seq[XlsxChart] ## authored charts (generated drawing)
    preserved*: seq[XlsxPreservedElement] ## inner-XML carry slots

  XlsxWriteOpts* = object
    ## Spill policy for large saves (mirrors `XlsxReadOpts` caps style).
    spillThresholdBytes*: int
    spillCapBytes*: int
    spillDir*: string ## parent for the spill dir ("" = system temp dir)

  XlsxCellStyle* = object
    ## Style input for `addStyle` (W3). Component types reuse the reader
    ## model so round-trips compare equal through `getCellStyle`.
    ## Gradient fills validate in `addStyle` (shading variant with
    ## matching stop colors, or explicit stops); unmodeled output
    ## fails loudly instead of silently degrading.
    numFmtCode*: string ## "" = General (builtin id 0)
    hasFont*: bool
    font*: XlsxFont
    hasFill*: bool
    fill*: XlsxFill
    hasBorder*: bool
    border*: XlsxBorder
    hasAlignment*: bool
    alignment*: XlsxAlignment
    hasProtection*: bool
    protection*: XlsxProtection
    hasQuotePrefix*: bool
    quotePrefix*: bool
    hasPivotButton*: bool
    pivotButton*: bool

  XlsxDoc* = object
    ## Owned workbook model (DOCX `DocxDocument` analogue).
    sheets*: seq[XlsxWSheet]
    sheetIdx*: Table[string, int] ## lowercased name -> sheets index
    sst*: seq[string]
    sstIndex*: Table[string, int]
    sstRuns*: Table[int, seq[XlsxRichRun]] ## rich entries by SST index
    sstTotal*: int ## total string-cell references (spec `count`)
    date1904*: bool
    coreProps*: XlsxDocProps
    workbookPr*: XlsxWorkbookPr
    fileVersion*: XlsxFileVersion
    workbookProtection*: XlsxWorkbookProtection
    hasWorkbookProtection*: bool
    bookViews*: seq[XlsxBookView]
    calcPr*: XlsxCalcPr
    calcChain*: seq[XlsxCalcChainEntry] ## carried chain (filtered at save)
    calcChainDrop*: bool ## true = omit chain + force fullCalcOnLoad
    dirtyCells*: Table[string, bool] ## "sheetId!Ref" edited via setters
    conformance*: string
    functionGroups*: seq[XlsxFunctionGroup]
    functionGroupsCount*: int
    hasFunctionGroups*: bool
    externalReferences*: seq[string]
    hasExternalReferences*: bool
    pivotCaches*: seq[XlsxPivotCache]
    hasPivotCaches*: bool
    fileRecoveryPr*: XlsxFileRecoveryPr
    hasFileRecoveryPr*: bool
    preservedWorkbook*: seq[XlsxPreservedElement]
    packageRels*: Table[string, seq[XlsxRelEntry]] ## owner part -> rels
    contentDefaults*: seq[XlsxContentDefault]
    contentOverrides*: seq[XlsxContentOverride]
    appProps*: XlsxAppProps
    hasAppProps*: bool
    customPropsTyped*: seq[XlsxCustomProp]
    authoredMedia*: seq[XlsxMediaPart] ## picture media parts
    persons*: seq[XlsxPerson] ## threaded-comment identities
    personsPart*: string ## persons part path, "" = conventional
    guidCounter*: int ## threaded GUID generation counter
    appCompany*: string
    customProps*: Table[string, string]
    definedNames*: seq[XlsxDefinedName]
    styleFonts*: seq[XlsxFont] ## index 0 = blank-template default
    styleFills*: seq[XlsxFill] ## 0 = none, 1 = gray125 (template parity)
    styleBorders*: seq[XlsxBorder] ## index 0 = empty (template parity)
    styleNumFmtIds*: Table[string, int] ## custom code -> id (>= 164)
    styleNumFmtOrder*: seq[string] ## custom codes in allocation order
    styleXfs*: seq[XlsxXf] ## index 0 = default; added styles never dedupe to 0
    styleCellStyleXfs*: seq[XlsxXf] ## named-style masters (open-edit carry)
    styleCellStyles*: seq[XlsxNamedStyle] ## named styles (Normal seeded)
    styleDxfs*: seq[XlsxDxf] ## differential styles for conditional formats
    styleIndexedColors*: seq[string] ## custom indexed palette (raw rgb)
    themeRaw*: seq[byte] ## source `xl/theme/theme1.xml` verbatim (W4 fidelity)
    rawParts*: Table[string, seq[byte]] ## unmodeled carry-through (W4)

const
  DefaultXlsxWriteSpillThresholdBytes* = 64 * 1024 * 1024
  DefaultXlsxWriteSpillCapBytes* = 512 * 1024 * 1024
  MaxSheetNameLen* = 31 ## UTF-16 code units, excelize parity
  MaxCellChars* = 32767 ## UTF-16 code units, excelize `TotalCellChars`

func defaultXlsxWriteOpts*(): XlsxWriteOpts =
  XlsxWriteOpts(spillThresholdBytes: DefaultXlsxWriteSpillThresholdBytes,
    spillCapBytes: DefaultXlsxWriteSpillCapBytes, spillDir: "")

# ------------------------------------------------------------ validation

func utf16Units(s: string): int =
  ## UTF-16 code-unit count (astral runes count 2). Invalid bytes count
  ## as single units rather than raising: the writer escapes, never
  ## rejects, cell text (refs and names are validated separately).
  var i = 0
  while i < s.len:
    let c = s[i].uint8
    var runeLen = 1
    var cp = c.int
    if (c and 0x80) == 0:
      runeLen = 1
    elif (c and 0xE0) == 0xC0:
      runeLen = 2
      cp = c.int and 0x1F
    elif (c and 0xF0) == 0xE0:
      runeLen = 3
      cp = c.int and 0x0F
    elif (c and 0xF8) == 0xF0:
      runeLen = 4
      cp = c.int and 0x07
    else:
      inc i
      inc result
      continue
    if i + runeLen > s.len:
      inc result
      break
    if runeLen > 1:
      for j in 1 ..< runeLen:
        cp = (cp shl 6) or (s[i + j].uint8.int and 0x3F)
    inc result, if cp > 0xFFFF: 2 else: 1
    i += runeLen

func truncateUtf16(s: string, maxUnits: int): string =
  ## Cut at a rune boundary so UTF-16 units stay within `maxUnits`.
  var units = 0
  var i = 0
  while i < s.len:
    let c = s[i].uint8
    var runeLen = 1
    var cp = c.int
    if (c and 0x80) == 0:
      runeLen = 1
    elif (c and 0xE0) == 0xC0:
      runeLen = 2
      cp = c.int and 0x1F
    elif (c and 0xF0) == 0xE0:
      runeLen = 3
      cp = c.int and 0x0F
    elif (c and 0xF8) == 0xF0:
      runeLen = 4
      cp = c.int and 0x07
    else:
      if units + 1 > maxUnits: break
      inc units
      inc i
      continue
    if i + runeLen > s.len: break
    if runeLen > 1:
      for j in 1 ..< runeLen:
        cp = (cp shl 6) or (s[i + j].uint8.int and 0x3F)
    let w = if cp > 0xFFFF: 2 else: 1
    if units + w > maxUnits: break
    units += w
    i += runeLen
  s[0 ..< i]

proc checkSheetName*(name: string) =
  ## excelize `checkSheetName` parity, minus the dup-exists path (dups
  ## fail in `addSheet`, documented above).
  if name == "":
    raise newException(XlsxError, "sheet name is blank")
  if utf16Units(name) > MaxSheetNameLen:
    raise newException(XlsxError,
      "sheet name exceeds 31 characters: " & name)
  if name.startsWith("'") or name.endsWith("'"):
    raise newException(XlsxError,
      "sheet name may not start or end with a single quote: " & name)
  for ch in [':', '\\', '/', '?', '*', '[', ']']:
    if ch in name:
      raise newException(XlsxError,
        "sheet name contains forbidden character '" & $ch & "': " & name)

func cellKey(col, row: int): int =
  (row - 1) * XlsxMaxCols + (col - 1)

func keyColRow(key: int): tuple[col, row: int] =
  ((key mod XlsxMaxCols) + 1, key div XlsxMaxCols + 1)

func excelFloatStr(v: float): string =
  ## Port of excelize `formatCellFloat(v, -1, 64)`: shortest `f` form,
  ## then 15-significant-digit truncation (zero-fill past the limit).
  if v.classify in {fcInf, fcNegInf, fcNan}: return $v
  var str = goFminus1(v)
  const maxPrec = 15
  let decimal = str.find('.')
  var significant = 0
  for idx in 0 ..< str.len:
    let ch = str[idx]
    if ch < '0' or ch > '9' or (significant == 0 and ch == '0'):
      continue
    inc significant
    if significant <= maxPrec: continue
    if decimal >= 0 and idx > decimal:
      result = str[0 ..< idx]
      if result.endsWith("."): result.setLen(result.len - 1)
      return
    var dec = decimal
    if dec < 0: dec = str.len
    var truncd = str[0 ..< dec]
    for _ in idx ..< truncd.len: truncd.add '0'
    return truncd
  str

func civilToSerial(y, mo, d, h, mi, s: int, fracSec: float,
    date1904: bool): float =
  ## Inverse of the reader's serial mapping (excelize `timeToExcelTime`
  ## parity): days since the epoch plus day fraction, with the Lotus
  ## 1900-02-29 quirk on the 1900 system only.
  let days = if date1904:
    (daysFromCivil(y, mo, d) - daysFromCivil(1904, 1, 1)).float
  else:
    (daysFromCivil(y, mo, d) - daysFromCivil(1899, 12, 31)).float
  result = days + (h.float * 3600.0 + mi.float * 60.0 + s.float) /
    86400.0 + fracSec / 86400.0
  if not date1904 and (y > 1900 or (y == 1900 and (mo > 2 or
      (mo == 2 and d > 28)))):
    result += 1.0

# ---------------------------------------------------------------- builder

proc newXlsxDoc*(date1904 = false): XlsxDoc =
  ## Fresh workbook with one sheet (`Sheet1`), empty SST, empty props.
  ## Deterministic: no timestamps are emitted unless the caller sets
  ## `coreProps.created/modified`.
  result = XlsxDoc(date1904: date1904,
    sheetIdx: initTable[string, int](),
    sstIndex: initTable[string, int](),
    sstRuns: initTable[int, seq[XlsxRichRun]](),
    customProps: initTable[string, string](),
    styleNumFmtIds: initTable[string, int](),
    packageRels: initTable[string, seq[XlsxRelEntry]](),
    dirtyCells: initTable[string, bool](),
    rawParts: initTable[string, seq[byte]]())
  result.sheets.add XlsxWSheet(name: "Sheet1", sheetId: 1,
    cells: initTable[int, XlsxWCell](),
    rowHeights: initTable[int, float](),
    rowHidden: initTable[int, bool](),
    rowStyleIdxs: initTable[int, int](),
    rowCustomFormat: initTable[int, bool](),
    rowProps: initTable[int, XlsxRowProps](),
    formatPr: XlsxSheetFormatPr(defaultRowHeight: 15.0,
      hasDefaultRowHeight: true))
  result.sheetIdx["sheet1"] = 0
  # Blank-template style seeds (excelize `templateStyles` parity): one
  # Calibri-11 font, none + gray125 fills, one empty border, one default
  # xf. `addStyle` appends past these, so style-free saves keep the W1
  # shape byte-identical.
  result.styleFonts.add XlsxFont(name: "Calibri", size: 11.0, family: 2,
    hasFamily: true)
  result.styleFills.add XlsxFill(kind: "pattern", pattern: "none")
  result.styleFills.add XlsxFill(kind: "pattern", pattern: "gray125")
  result.styleBorders.add XlsxBorder()
  result.styleXfs.add XlsxXf(numFmtId: 0, fontId: 0, fillId: 0,
    borderId: 0, xfId: 0)
  result.styleCellStyleXfs.add XlsxXf(numFmtId: 0, fontId: 0, fillId: 0,
    borderId: 0, xfId: -1)
  result.styleCellStyles.add XlsxNamedStyle(name: "Normal", xfId: 0,
    builtinId: 0, hasBuiltinId: true)
  result.fileVersion = XlsxFileVersion(appName: "xl", lastEdited: "6",
    lowestEdited: "6", rupBuild: "14420")
  result.calcPr = XlsxCalcPr(calcId: 122211)

proc sheetIndex(doc: XlsxDoc, sheet: string): int =
  let key = sheet.toLowerAscii()
  if not doc.sheetIdx.hasKey(key):
    raise newException(XlsxError, "unknown sheet: " & sheet)
  doc.sheetIdx[key]

proc addSheet*(doc: var XlsxDoc, name: string) =
  ## Append a sheet. Blank/forbidden/overlong names and case-insensitive
  ## duplicates fail loudly with `XlsxError`.
  checkSheetName(name)
  if doc.sheetIdx.hasKey(name.toLowerAscii()):
    raise newException(XlsxError, "duplicate sheet name: " & name)
  var maxId = 0
  for s in doc.sheets:
    if s.sheetId > maxId: maxId = s.sheetId
  doc.sheets.add XlsxWSheet(name: name, sheetId: maxId + 1,
    cells: initTable[int, XlsxWCell](),
    rowHeights: initTable[int, float](),
    rowHidden: initTable[int, bool](),
    rowStyleIdxs: initTable[int, int](),
    rowCustomFormat: initTable[int, bool](),
    rowProps: initTable[int, XlsxRowProps](),
    formatPr: XlsxSheetFormatPr(defaultRowHeight: 15.0,
      hasDefaultRowHeight: true))
  doc.sheetIdx[name.toLowerAscii()] = doc.sheets.high

proc internString(doc: var XlsxDoc, value: string): int =
  ## SST dedupe with `TotalCellChars` truncation. Returns the index.
  let v = truncateUtf16(value, MaxCellChars)
  if doc.sstIndex.hasKey(v): return doc.sstIndex[v]
  result = doc.sst.len
  doc.sst.add v
  doc.sstIndex[v] = result

proc truncateRichRuns(runs: seq[XlsxRichRun]): seq[XlsxRichRun] =
  ## Cumulative `MaxCellChars` truncation across runs (UTF-16 units).
  var remaining = MaxCellChars
  for run in runs:
    if remaining <= 0: break
    var r = run
    r.text = truncateUtf16(r.text, remaining)
    remaining -= utf16Units(r.text)
    result.add r

proc runsPlainText(runs: seq[XlsxRichRun]): string =
  for r in runs:
    result.add r.text

proc isPlainRuns(runs: seq[XlsxRichRun]): bool =
  ## True when runs carry no formatting worth preserving as rich SST.
  runs.len == 0 or (runs.len == 1 and not runs[0].hasFont)

proc internRich(doc: var XlsxDoc, runsIn: seq[XlsxRichRun]): int =
  ## Rich SST intern: dedupe by structural run equality against rich
  ## entries; plain-normalizing runs delegate to `internString`.
  ## Caller owns `sstTotal` accounting (like `internString` callers).
  let runs = truncateRichRuns(runsIn)
  let plain = runsPlainText(runs)
  if isPlainRuns(runs):
    return doc.internString(plain)
  for idx, existing in doc.sstRuns.pairs:
    if existing == runs and idx < doc.sst.len and doc.sst[idx] == plain:
      return idx
  result = doc.sst.len
  doc.sst.add plain
  doc.sstIndex[plain] = result
  doc.sstRuns[result] = runs

proc putCell(doc: var XlsxDoc, sheet, cellRef: string, cell: XlsxWCell) =
  let idx = doc.sheetIndex(sheet)
  if doc.sheets[idx].isChartSheet:
    raise newException(XlsxError,
      "cannot set cells on chartsheet: " & sheet)
  let (col, row) = splitCellRef(cellRef)
  doc.dirtyCells[$doc.sheets[idx].sheetId & "!" &
    joinCellName(col, row)] = true
  doc.sheets[idx].cells[cellKey(col, row)] = cell

proc setCellStr*(doc: var XlsxDoc, sheet, cellRef, value: string) =
  ## Shared-string cell (SST-deduped, truncated at 32767 UTF-16 units).
  let t = truncateUtf16(value, MaxCellChars)
  discard doc.internString(t)
  inc doc.sstTotal
  doc.putCell(sheet, cellRef, XlsxWCell(kind: wckString, strVal: t))

proc setCellRichText*(doc: var XlsxDoc, sheet, cellRef: string,
    runs: seq[XlsxRichRun]) =
  ## Rich-text string cell (per-run fonts; runs reuse the reader
  ## model so `getCellRichText` round-trips). Empty run lists and
  ## empty total text fail loudly; use `setCellStr` for plain cells.
  if runs.len == 0:
    raise newException(XlsxError, "rich text runs are empty")
  let norm = truncateRichRuns(runs)
  let plain = runsPlainText(norm)
  if plain == "":
    raise newException(XlsxError, "rich text is empty")
  discard doc.internRich(norm)
  inc doc.sstTotal
  doc.putCell(sheet, cellRef, XlsxWCell(kind: wckString, strVal: plain,
    runs: norm))

proc setCellNum*(doc: var XlsxDoc, sheet, cellRef: string, value: float) =
  ## Numeric cell (15-significant-digit `formatCellFloat` form).
  ## Non-finite values store as shared strings in Go `fmt.Sprint` form
  ## ("Inf", "-Inf", "NaN"), excelize `SetCellFloat` parity (which
  ## delegates to `SetCellStr`; Nim `$` would render "inf"/"nan").
  if value.classify == fcInf:
    doc.setCellStr(sheet, cellRef, "Inf")
    return
  if value.classify == fcNegInf:
    doc.setCellStr(sheet, cellRef, "-Inf")
    return
  if value.classify == fcNan:
    doc.setCellStr(sheet, cellRef, "NaN")
    return
  doc.putCell(sheet, cellRef,
    XlsxWCell(kind: wckNumber, numRaw: excelFloatStr(value)))

proc setCellInt*(doc: var XlsxDoc, sheet, cellRef: string, value: int64) =
  ## Integer cell: exact decimal (excelize `SetCellInt` parity, no
  ## 15-digit truncation on the integer path).
  doc.putCell(sheet, cellRef,
    XlsxWCell(kind: wckNumber, numRaw: $value))

proc setCellBool*(doc: var XlsxDoc, sheet, cellRef: string, value: bool) =
  ## Boolean cell (`t="b"`, `1`/`0`).
  doc.putCell(sheet, cellRef, XlsxWCell(kind: wckBool, boolVal: value))

proc setCellError*(doc: var XlsxDoc, sheet, cellRef, errText: string) =
  ## Error cell (`t="e"`, e.g. `#DIV/0!`). Empty text fails loudly.
  if errText == "":
    raise newException(XlsxError, "error text is empty")
  doc.putCell(sheet, cellRef, XlsxWCell(kind: wckError, errText: errText))

proc setCellDate*(doc: var XlsxDoc, sheet, cellRef: string,
    dt: DateTime) =
  ## Date cell: serial number in the workbook date system. Dates on or
  ## before the epoch (`serial <= 0`) fail loudly instead of silently
  ## degrading to strings (divergence from excelize, documented above).
  let frac = dt.nanosecond.float / 1e9
  let serial = civilToSerial(dt.year, dt.month.ord, dt.monthday,
    dt.hour, dt.minute, dt.second, frac, doc.date1904)
  if serial <= 0.0:
    raise newException(XlsxError,
      "date precedes the workbook epoch: " & $dt)
  doc.putCell(sheet, cellRef, XlsxWCell(kind: wckDate,
    dateSerial: serial))

proc setCellFormula*(doc: var XlsxDoc, sheet, cellRef, formula: string) =
  ## Formula cell without a cached value (recalc on load). Empty
  ## formulas fail loudly; the leading `=` is never stored (callers
  ## pass `SUM(A1:A2)`, not `=SUM(A1:A2)`).
  if formula == "":
    raise newException(XlsxError, "formula is empty")
  if formula.startsWith("="):
    raise newException(XlsxError,
      "formula must not start with '=': " & formula)
  doc.putCell(sheet, cellRef, XlsxWCell(kind: wckFormula,
    formula: formula, cachedVal: "", cachedIsStr: false))

proc setCellFormulaValue*(doc: var XlsxDoc, sheet, cellRef,
    formula: string, cached: float) =
  ## Formula with a numeric cached value (`<v>`, no `t`).
  if formula == "":
    raise newException(XlsxError, "formula is empty")
  if formula.startsWith("="):
    raise newException(XlsxError,
      "formula must not start with '=': " & formula)
  if cached.classify in {fcNan, fcInf, fcNegInf}:
    raise newException(XlsxError, "formula cached value is non-finite")
  doc.putCell(sheet, cellRef, XlsxWCell(kind: wckFormula,
    formula: formula, cachedVal: excelFloatStr(cached),
    cachedIsStr: false))

proc setCellFormulaStr*(doc: var XlsxDoc, sheet, cellRef, formula,
    cached: string) =
  ## Formula with a string cached value (`t="str"`).
  if formula == "":
    raise newException(XlsxError, "formula is empty")
  if formula.startsWith("="):
    raise newException(XlsxError,
      "formula must not start with '=': " & formula)
  doc.putCell(sheet, cellRef, XlsxWCell(kind: wckFormula,
    formula: formula,
    cachedVal: truncateUtf16(cached, MaxCellChars), cachedIsStr: true,
    cachedKind: "str"))

proc setCellFormulaBool*(doc: var XlsxDoc, sheet, cellRef,
    formula: string, cached: bool) =
  ## Formula with a boolean cached value (`t="b"`).
  if formula == "":
    raise newException(XlsxError, "formula is empty")
  if formula.startsWith("="):
    raise newException(XlsxError,
      "formula must not start with '=': " & formula)
  doc.putCell(sheet, cellRef, XlsxWCell(kind: wckFormula,
    formula: formula, cachedVal: if cached: "1" else: "0",
    cachedKind: "b"))

proc setCellFormulaError*(doc: var XlsxDoc, sheet, cellRef,
    formula, errText: string) =
  ## Formula with an error cached value (`t="e"`, e.g. `#DIV/0!`).
  if formula == "":
    raise newException(XlsxError, "formula is empty")
  if formula.startsWith("="):
    raise newException(XlsxError,
      "formula must not start with '=': " & formula)
  if errText == "":
    raise newException(XlsxError, "error text is empty")
  doc.putCell(sheet, cellRef, XlsxWCell(kind: wckFormula,
    formula: formula, cachedVal: errText, cachedKind: "e"))

proc setCellArrayFormula*(doc: var XlsxDoc, sheet, refRange,
    formula: string) =
  ## Array-entered formula over a range (`t="array"` on the anchor
  ## cell only, no cached value). Member cells are plain setters.
  if formula == "":
    raise newException(XlsxError, "formula is empty")
  if formula.startsWith("="):
    raise newException(XlsxError,
      "formula must not start with '=': " & formula)
  let (fc, fr, lc, lr) = parseMergeBounds(refRange, "setCellArrayFormula")
  let anchor = joinCellName(fc, fr)
  let canon = if fc == lc and fr == lr: anchor
    else: anchor & ":" & joinCellName(lc, lr)
  doc.putCell(sheet, anchor, XlsxWCell(kind: wckFormula,
    formula: formula, ftype: "array", `ref`: canon))

proc setCellArrayFormulaValue*(doc: var XlsxDoc, sheet, refRange,
    formula: string, cached: float) =
  ## Array formula with a numeric cached value on the anchor cell.
  if cached.classify in {fcNan, fcInf, fcNegInf}:
    raise newException(XlsxError, "formula cached value is non-finite")
  doc.setCellArrayFormula(sheet, refRange, formula)
  let (fc, fr, _, _) = parseMergeBounds(refRange, "setCellArrayFormulaValue")
  let idx = doc.sheetIndex(sheet)
  var cell = doc.sheets[idx].cells[cellKey(fc, fr)]
  cell.cachedVal = excelFloatStr(cached)
  doc.sheets[idx].cells[cellKey(fc, fr)] = cell

proc setCellArrayFormulaStr*(doc: var XlsxDoc, sheet, refRange,
    formula, cached: string) =
  ## Array formula with a string cached value (`t="str"` anchor).
  doc.setCellArrayFormula(sheet, refRange, formula)
  let (fc, fr, _, _) = parseMergeBounds(refRange, "setCellArrayFormulaStr")
  let idx = doc.sheetIndex(sheet)
  var cell = doc.sheets[idx].cells[cellKey(fc, fr)]
  cell.cachedVal = truncateUtf16(cached, MaxCellChars)
  cell.cachedIsStr = true
  cell.cachedKind = "str"
  doc.sheets[idx].cells[cellKey(fc, fr)] = cell

# ------------------------------------------------------- W2: sheet extras

proc addMerge*(doc: var XlsxDoc, sheet, mergeRef: string) =
  ## Declare a merged range (`A1:B2`, absolutes and reversed corners
  ## accepted, same normalization as the reader). Invalid refs and
  ## ranges overlapping an earlier merge fail loudly with `XlsxError`
  ## (the reader tolerates overlaps file-order-first; the builder
  ## refuses to author ambiguity).
  let (firstCol, firstRow, lastCol, lastRow) =
    parseMergeBounds(mergeRef, "addMerge")
  let idx = doc.sheetIndex(sheet)
  for m in doc.sheets[idx].merges:
    if firstCol <= m.lastCol and lastCol >= m.firstCol and
        firstRow <= m.lastRow and lastRow >= m.firstRow:
      raise newException(XlsxError,
        "overlapping merge range: " & mergeRef)
  doc.sheets[idx].merges.add XlsxMerge(`ref`: mergeRef,
    firstRow: firstRow, lastRow: lastRow, firstCol: firstCol,
    lastCol: lastCol)

proc setColWidth*(doc: var XlsxDoc, sheet: string, minCol, maxCol: int,
    width: float) =
  ## Explicit column width over an inclusive range. Appended in call
  ## order; overlapping ranges read back last-wins (reader parity).
  ## Non-positive widths fail loudly (hide via `setColHidden`).
  if minCol < 1 or maxCol < 1 or minCol > XlsxMaxCols or
      maxCol > XlsxMaxCols or minCol > maxCol:
    raise newException(XlsxError,
      "column range out of range: " & $minCol & "-" & $maxCol)
  if width <= 0.0:
    raise newException(XlsxError,
      "column width must be positive: " & $width)
  let idx = doc.sheetIndex(sheet)
  doc.sheets[idx].cols.add XlsxCol(min: minCol, max: maxCol,
    width: width, hasWidth: true)

proc setColHidden*(doc: var XlsxDoc, sheet: string, minCol, maxCol: int,
    hidden = true) =
  ## Hidden flag over an inclusive column range (appended, last-wins).
  if minCol < 1 or maxCol < 1 or minCol > XlsxMaxCols or
      maxCol > XlsxMaxCols or minCol > maxCol:
    raise newException(XlsxError,
      "column range out of range: " & $minCol & "-" & $maxCol)
  let idx = doc.sheetIndex(sheet)
  doc.sheets[idx].cols.add XlsxCol(min: minCol, max: maxCol, hidden: hidden)

proc setRowHeight*(doc: var XlsxDoc, sheet: string, row: int,
    height: float) =
  ## Explicit row height. Non-positive heights fail loudly.
  if row < 1 or row > XlsxMaxRows:
    raise newException(XlsxError, "row out of range: " & $row)
  if height <= 0.0:
    raise newException(XlsxError,
      "row height must be positive: " & $height)
  let idx = doc.sheetIndex(sheet)
  doc.sheets[idx].rowHeights[row] = height
  var props = doc.sheets[idx].rowProps.getOrDefault(row)
  props.customHeight = true
  doc.sheets[idx].rowProps[row] = props

proc setRowHidden*(doc: var XlsxDoc, sheet: string, row: int,
    hidden = true) =
  ## Hidden flag for one row.
  if row < 1 or row > XlsxMaxRows:
    raise newException(XlsxError, "row out of range: " & $row)
  let idx = doc.sheetIndex(sheet)
  doc.sheets[idx].rowHidden[row] = hidden

proc addHyperlink*(doc: var XlsxDoc, sheet, cellRef, target: string,
    location = "", display = "", tooltip = "") =
  ## Hyperlink over a cell or range (`parseMergeBounds` validation, so
  ## ranges accepted). External links (`target`) serialize through the
  ## sheet's `.rels` (`TargetMode="External"`, `rIdH1...` minting);
  ## internal jumps (`location`, no `target`) inline the destination.
  ## Both empty fails loudly; unknown sheets fail loudly. A dangling
  ## `r:id` is never authored (the reader tolerates them, the builder
  ## refuses to).
  discard parseMergeBounds(cellRef, "addHyperlink")
  if target == "" and location == "":
    raise newException(XlsxError,
      "hyperlink needs a target or location: " & cellRef)
  let idx = doc.sheetIndex(sheet)
  doc.sheets[idx].hyperlinks.add XlsxHyperlink(cell: cellRef,
    target: target, location: location, display: display,
    tooltip: tooltip)

proc addDefinedName*(doc: var XlsxDoc, name, refersTo: string,
    scope = "Workbook", hidden = false, comment = "") =
  ## Workbook defined name. Empty/overlong names, names that parse as a
  ## cell reference, and unknown scopes fail loudly. One leading `=` on
  ## `refersTo` is stripped (the same normalization the reader applies);
  ## an empty remainder fails loudly.
  if name == "":
    raise newException(XlsxError, "defined name is blank")
  if utf16Units(name) > 255:
    raise newException(XlsxError,
      "defined name exceeds 255 characters: " & name)
  var isCellRef = true
  try:
    discard splitCellRef(name)
  except XlsxError:
    isCellRef = false
  if isCellRef:
    raise newException(XlsxError,
      "defined name must not be a cell reference: " & name)
  var canonScope = scope
  if scope != "Workbook":
    # Canonical sheet name (case-insensitive, reader parity).
    var found = ""
    for s in doc.sheets:
      if s.name.cmpIgnoreCase(scope) == 0:
        found = s.name
        break
    if found == "":
      raise newException(XlsxError, "unknown sheet: " & scope)
    canonScope = found
  var target = refersTo
  if target.startsWith("="): target = target[1 .. ^1]
  if target == "":
    raise newException(XlsxError, "defined name target is empty")
  doc.definedNames.add XlsxDefinedName(name: name, refersTo: target,
    scope: canonScope, hidden: hidden, comment: comment)

# ------------------------------------------------------- W3+: sheet/workbook

proc setSheetState*(doc: var XlsxDoc, sheet, state: string) =
  ## Set sheet visibility (`visible`/`hidden`/`veryHidden`). Unknown
  ## states and sheets fail loudly. At least one sheet must stay
  ## visible for Excel to accept the workbook; that rule is the
  ## caller's (the host may repair, we do not hide the last sheet
  ## silently by refusing an otherwise valid request).
  if state notin ["visible", "hidden", "veryHidden"]:
    raise newException(XlsxError, "unknown sheet state: " & state)
  let idx = doc.sheetIndex(sheet)
  doc.sheets[idx].state = state

proc setActiveSheet*(doc: var XlsxDoc, sheet: string) =
  ## Mark one sheet active (`bookViews[0].activeTab` plus the first
  ## modeled view's `tabSelected` on every sheet). Unknown sheets
  ## fail loudly.
  let idx = doc.sheetIndex(sheet)
  if doc.bookViews.len == 0:
    doc.bookViews.add XlsxBookView()
  doc.bookViews[0].activeTab = idx
  doc.bookViews[0].hasActiveTab = true
  for i in 0 ..< doc.sheets.len:
    if doc.sheets[i].views.len > 0:
      doc.sheets[i].views[0].tabSelected = i == idx

proc freezePanes*(doc: var XlsxDoc, sheet, cellRef: string) =
  ## Freeze panes at a cell (`freezePanes(doc, "Sheet1", "C3")`
  ## freezes columns A-B and rows 1-2, excelize `SetSheetView` pane
  ## parity). Replaces the first view's pane and selections; `A1`
  ## fails loudly (nothing to freeze).
  let (col, row) = splitCellRef(cellRef)
  if col == 1 and row == 1:
    raise newException(XlsxError, "freeze pane at A1 freezes nothing")
  let idx = doc.sheetIndex(sheet)
  var view = if doc.sheets[idx].views.len > 0: doc.sheets[idx].views[0]
    else: XlsxSheetView()
  var pane = XlsxPane(xSplit: float(col - 1), ySplit: float(row - 1),
    topLeftCell: cellRef, state: "frozen")
  var selections: seq[XlsxSelection] = @[]
  if col > 1 and row > 1:
    pane.activePane = "bottomRight"
    selections.add XlsxSelection(pane: "topRight",
      activeCell: joinCellName(col, 1), sqref: joinCellName(col, 1))
    selections.add XlsxSelection(pane: "bottomLeft",
      activeCell: joinCellName(1, row), sqref: joinCellName(1, row))
    selections.add XlsxSelection(pane: "bottomRight",
      activeCell: cellRef, sqref: cellRef)
  elif row > 1:
    pane.activePane = "bottomLeft"
    selections.add XlsxSelection(pane: "bottomLeft",
      activeCell: cellRef, sqref: cellRef)
  else:
    pane.activePane = "topRight"
    selections.add XlsxSelection(pane: "topRight",
      activeCell: cellRef, sqref: cellRef)
  view.hasPane = true
  view.pane = pane
  view.selections = selections
  if doc.sheets[idx].views.len > 0:
    doc.sheets[idx].views[0] = view
  else:
    doc.sheets[idx].views.add view

proc setPrintOptions*(doc: var XlsxDoc, sheet: string,
    opts: XlsxPrintOptions) =
  ## Set `<printOptions>` flags (gridLines/headings/centering).
  let idx = doc.sheetIndex(sheet)
  doc.sheets[idx].printOptions = opts
  doc.sheets[idx].hasPrintOptions = true

proc setPageMargins*(doc: var XlsxDoc, sheet: string,
    margins: XlsxPageMargins) =
  ## Set `<pageMargins>` (inches).
  let idx = doc.sheetIndex(sheet)
  doc.sheets[idx].pageMargins = margins
  doc.sheets[idx].hasPageMargins = true

proc setPageSetup*(doc: var XlsxDoc, sheet: string,
    setup: XlsxPageSetup) =
  ## Set `<pageSetup>`. Orientation/pageOrder values and negative
  ## fit dimensions fail loudly; other values pass through verbatim.
  if setup.orientation notin ["", "portrait", "landscape"]:
    raise newException(XlsxError,
      "unknown page orientation: " & setup.orientation)
  if setup.pageOrder notin ["", "downThenOver", "overThenDown"]:
    raise newException(XlsxError, "unknown page order: " & setup.pageOrder)
  if setup.hasFitToWidth and setup.fitToWidth < 0:
    raise newException(XlsxError, "fitToWidth must not be negative")
  if setup.hasFitToHeight and setup.fitToHeight < 0:
    raise newException(XlsxError, "fitToHeight must not be negative")
  let idx = doc.sheetIndex(sheet)
  doc.sheets[idx].pageSetup = setup
  doc.sheets[idx].hasPageSetup = true

proc setHeaderFooter*(doc: var XlsxDoc, sheet: string,
    hf: XlsxHeaderFooter) =
  ## Set `<headerFooter>` texts (Excel &-codes verbatim).
  let idx = doc.sheetIndex(sheet)
  doc.sheets[idx].headerFooter = hf
  doc.sheets[idx].hasHeaderFooter = true

proc addRowBreak*(doc: var XlsxDoc, sheet: string, afterRow: int,
    manual = true) =
  ## Manual page break after a row (1-based row it follows).
  if afterRow < 1 or afterRow >= XlsxMaxRows:
    raise newException(XlsxError,
      "row break out of range: " & $afterRow)
  let idx = doc.sheetIndex(sheet)
  doc.sheets[idx].hasRowBreaks = true
  doc.sheets[idx].rowBreaks.brks.add XlsxBrk(id: afterRow, min: 0,
    max: 16383, man: manual)

proc addColBreak*(doc: var XlsxDoc, sheet: string, afterCol: int,
    manual = true) =
  ## Manual page break after a column (1-based column it follows).
  if afterCol < 1 or afterCol >= XlsxMaxCols:
    raise newException(XlsxError,
      "column break out of range: " & $afterCol)
  let idx = doc.sheetIndex(sheet)
  doc.sheets[idx].hasColBreaks = true
  doc.sheets[idx].colBreaks.brks.add XlsxBrk(id: afterCol, min: 0,
    max: XlsxMaxRows, man: manual)

proc setAutoFilter*(doc: var XlsxDoc, sheet, rangeRef: string,
    columns: seq[XlsxFilterColumn] = @[]) =
  ## Set `<autoFilter>` over a range with optional per-column criteria
  ## (excelize `AutoFilter` parity). Bad ranges and negative column
  ## ids fail loudly.
  discard parseMergeBounds(rangeRef, "setAutoFilter")
  for c in columns:
    if c.colId < 0:
      raise newException(XlsxError, "filter column id is negative")
  let idx = doc.sheetIndex(sheet)
  doc.sheets[idx].autoFilter = XlsxAutoFilter(`ref`: rangeRef,
    columns: columns)
  doc.sheets[idx].hasAutoFilter = true

proc clearAutoFilter*(doc: var XlsxDoc, sheet: string) =
  ## Remove `<autoFilter>` and `<sortState>` from a sheet.
  let idx = doc.sheetIndex(sheet)
  doc.sheets[idx].hasAutoFilter = false
  doc.sheets[idx].autoFilter = XlsxAutoFilter()
  doc.sheets[idx].hasSortState = false
  doc.sheets[idx].sortState = XlsxSortState()

proc setSortState*(doc: var XlsxDoc, sheet: string,
    sortState: XlsxSortState) =
  ## Set `<sortState>`; its `ref` must be a valid range.
  if sortState.`ref` == "":
    raise newException(XlsxError, "sortState ref is empty")
  discard parseMergeBounds(sortState.`ref`, "setSortState")
  let idx = doc.sheetIndex(sheet)
  doc.sheets[idx].sortState = sortState
  doc.sheets[idx].hasSortState = true

proc protectSheet*(doc: var XlsxDoc, sheet: string,
    prot: XlsxSheetProtection) =
  ## Set `<sheetProtection>`. Hash/password attrs store verbatim;
  ## hashing a plain password (excelize `ProtectSheet` does this
  ## when given algorithm options) is the caller's job here.
  let idx = doc.sheetIndex(sheet)
  doc.sheets[idx].sheetProtection = prot
  doc.sheets[idx].hasSheetProtection = true

proc setPhoneticPr*(doc: var XlsxDoc, sheet: string,
    pr: XlsxPhoneticPr) =
  ## Set `<phoneticPr>` display properties.
  let idx = doc.sheetIndex(sheet)
  doc.sheets[idx].phoneticPr = pr
  doc.sheets[idx].hasPhoneticPr = true

proc setIgnoredErrors*(doc: var XlsxDoc, sheet: string,
    errors: seq[XlsxIgnoredError]) =
  ## Set `<ignoredErrors>` ranges (each sqref validated).
  for e in errors:
    discard parseMergeBounds(e.sqref, "setIgnoredErrors")
  let idx = doc.sheetIndex(sheet)
  doc.sheets[idx].ignoredErrors = errors
  doc.sheets[idx].hasIgnoredErrors = true

proc addTablePartRef*(doc: var XlsxDoc, sheet, rid: string) =
  ## Append a `<tableParts>` relationship id (preservation/authoring
  ## hook; the table part and its sheet rel ride along in P2d).
  if rid == "":
    raise newException(XlsxError, "table part rid is empty")
  let idx = doc.sheetIndex(sheet)
  doc.sheets[idx].hasTableParts = true
  doc.sheets[idx].tableParts.add rid

proc tableHeaderRows(t: XlsxTable): int =
  ## Resolved header row count: explicit showHeaderRow=false wins,
  ## then headerRowCount, else the OOXML default of 1.
  if t.hasShowHeaderRow and not t.showHeaderRow: 0
  elif t.hasHeaderRowCount: t.headerRowCount
  else: 1

proc nextTableNum(doc: XlsxDoc): int =
  ## Next free table part number past authored tables, carried raw
  ## table parts, and carried table rel targets.
  var maxN = 0
  for s in doc.sheets:
    for t in s.tables:
      maxN = max(maxN, t.partNum)
  for name in doc.rawParts.keys:
    if name.startsWith("xl/tables/table") and name.endsWith(".xml"):
      let mid = name["xl/tables/table".len ..< name.len - 4]
      try: maxN = max(maxN, parseInt(mid))
      except ValueError: discard
  for owner, entries in doc.packageRels:
    discard owner
    for e in entries:
      if not e.relType.endsWith("/table"): continue
      let at = e.target.rfind("table")
      if at < 0: continue
      var digits = ""
      var i = at + 5
      while i < e.target.len and e.target[i] in {'0' .. '9'}:
        digits.add e.target[i]
        inc i
      if digits != "":
        try: maxN = max(maxN, parseInt(digits))
        except ValueError: discard
  maxN + 1

proc checkTableName(name: string) =
  ## Excelize `checkDefinedName` table-name rules (subset): letter,
  ## underscore, or backslash start; alnum/underscore/dot after; no
  ## spaces; not a cell reference; at most 255 chars.
  if name == "" or name.len > 255:
    raise newException(XlsxError, "table name is blank or too long")
  if name[0] notin {'A' .. 'Z', 'a' .. 'z', '_', '\\'}:
    raise newException(XlsxError, "bad table name: " & name)
  for ch in name[1 .. ^1]:
    if ch notin {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '_', '.'}:
      raise newException(XlsxError, "bad table name: " & name)
  var isCellRef = true
  try:
    discard splitCellRef(name)
  except XlsxError:
    isCellRef = false
  if isCellRef:
    raise newException(XlsxError,
      "table name must not be a cell reference: " & name)

proc addTable*(doc: var XlsxDoc, sheet: string, table: XlsxTable): int =
  ## Author a table (ListObject) over a range, returning its part
  ## number. Columns derive from string header cells when not given.
  ## Bad ranges/names, duplicate names, overlapping tables, and
  ## missing/non-string headers fail loudly. Carried tables (raw
  ## parts from open-edit) are not name/overlap-checked.
  let idx = doc.sheetIndex(sheet)
  if doc.sheets[idx].isChartSheet:
    raise newException(XlsxError, "cannot add a table to a chartsheet")
  let (fc, fr, lc, lr) = parseMergeBounds(table.`ref`, "addTable")
  let headerRows = tableHeaderRows(table)
  if headerRows < 0:
    raise newException(XlsxError, "table headerRowCount is negative")
  if lr - fr + 1 < headerRows + 1:
    raise newException(XlsxError,
      "table needs at least a header row and one data row: " & table.`ref`)
  if table.totalsRowCount < 0:
    raise newException(XlsxError, "table totalsRowCount is negative")
  for s in doc.sheets:
    for other in s.tables:
      let (ofc, ofr, olc, olr) = parseMergeBounds(other.`ref`, "addTable")
      if fc <= olc and lc >= ofc and fr <= olr and lr >= ofr:
        raise newException(XlsxError,
          "table range overlaps existing table: " & other.name)
  let partNum = doc.nextTableNum()
  var stored = table
  stored.partNum = partNum
  stored.tableId = partNum
  if stored.name == "":
    stored.name = "Table" & $partNum
  checkTableName(stored.name)
  for s in doc.sheets:
    for other in s.tables:
      if other.name.cmpIgnoreCase(stored.name) == 0:
        raise newException(XlsxError,
          "duplicate table name: " & stored.name)
  if stored.columns.len == 0:
    if headerRows == 0:
      for col in fc .. lc:
        stored.columns.add XlsxTableColumn(name: "Column" & $(col - fc + 1))
    else:
      for col in fc .. lc:
        let key = cellKey(col, fr)
        if not doc.sheets[idx].cells.hasKey(key) or
            doc.sheets[idx].cells[key].kind != wckString or
            doc.sheets[idx].cells[key].strVal == "":
          raise newException(XlsxError,
            "table header cell must be a non-empty string: " &
            joinCellName(col, fr))
        stored.columns.add XlsxTableColumn(
          name: doc.sheets[idx].cells[key].strVal)
  else:
    if stored.columns.len != lc - fc + 1:
      raise newException(XlsxError,
        "table column count does not match range width")
  for i, c in stored.columns:
    if c.name == "":
      raise newException(XlsxError, "table column name is empty")
    for j in 0 ..< i:
      if stored.columns[j].name.cmpIgnoreCase(c.name) == 0:
        raise newException(XlsxError,
          "duplicate table column name: " & c.name)
  doc.sheets[idx].tables.add stored
  partNum

# ------------------------------------------------------- W4d: pictures

proc sniffImageExt(data: seq[byte]): string =
  ## Magic-byte extension sniff (png/jpeg/gif/bmp), "" when unknown.
  if data.len >= 8 and data[0] == 0x89'u8 and data[1] == 'P'.byte and
      data[2] == 'N'.byte and data[3] == 'G'.byte:
    return "png"
  if data.len >= 3 and data[0] == 0xFF'u8 and data[1] == 0xD8'u8 and
      data[2] == 0xFF'u8:
    return "jpeg"
  if data.len >= 4 and data[0] == 'G'.byte and data[1] == 'I'.byte and
      data[2] == 'F'.byte and data[3] == '8'.byte:
    return "gif"
  if data.len >= 2 and data[0] == 'B'.byte and data[1] == 'M'.byte:
    return "bmp"
  ""

proc sniffImageSize(data: seq[byte]): tuple[ok: bool, w, h: int] =
  ## Pixel dimensions from png/gif/bmp/jpeg headers; not ok otherwise.
  let ext = sniffImageExt(data)
  case ext
  of "png":
    if data.len < 24: return (false, 0, 0)
    let w = (int(data[16]) shl 24) or (int(data[17]) shl 16) or
      (int(data[18]) shl 8) or int(data[19])
    let h = (int(data[20]) shl 24) or (int(data[21]) shl 16) or
      (int(data[22]) shl 8) or int(data[23])
    (w > 0 and h > 0, w, h)
  of "gif":
    if data.len < 10: return (false, 0, 0)
    let w = int(data[6]) or (int(data[7]) shl 8)
    let h = int(data[8]) or (int(data[9]) shl 8)
    (w > 0 and h > 0, w, h)
  of "bmp":
    if data.len < 26: return (false, 0, 0)
    let w = int(data[18]) or (int(data[19]) shl 8) or
      (int(data[20]) shl 16) or (int(data[21]) shl 24)
    var h = int(data[22]) or (int(data[23]) shl 8) or
      (int(data[24]) shl 16) or (int(data[25]) shl 24)
    if h < 0: h = -h
    (w > 0 and h > 0, w, h)
  of "jpeg":
    var pos = 2
    while pos + 9 < data.len:
      if data[pos] != 0xFF'u8:
        inc pos
        continue
      let marker = data[pos + 1]
      if marker in {0xD8'u8, 0xD9'u8, 0x01'u8} or
          (marker >= 0xD0'u8 and marker <= 0xD7'u8):
        pos += 2
        continue
      let segLen = (int(data[pos + 2]) shl 8) or int(data[pos + 3])
      if segLen < 2: return (false, 0, 0)
      if marker in {0xC0'u8, 0xC1'u8, 0xC2'u8}:
        let h = (int(data[pos + 5]) shl 8) or int(data[pos + 6])
        let w = (int(data[pos + 7]) shl 8) or int(data[pos + 8])
        return (w > 0 and h > 0, w, h)
      pos += 2 + segLen
    (false, 0, 0)
  else:
    (false, 0, 0)

proc normalizePicExt(ext: string, data: seq[byte]): string =
  ## Excelize `supportedImageTypes` parity (jpg->jpeg, tif->tiff).
  var cand = if ext != "": ext else: sniffImageExt(data)
  if cand.startsWith("."): cand = cand[1 .. ^1]
  cand = cand.toLowerAscii()
  if cand == "jpg": cand = "jpeg"
  elif cand == "tif": cand = "tiff"
  const supported = ["bmp", "emf", "emz", "gif", "ico", "jpeg", "png",
    "svg", "tiff", "wmf", "wmz"]
  if cand notin supported:
    raise newException(XlsxError,
      "unsupported picture extension: " & cand)
  cand

proc picContentType(ext: string): string =
  ## Content type for a normalized media extension.
  case ext
  of "png": "image/png"
  of "jpeg": "image/jpeg"
  of "gif": "image/gif"
  of "bmp": "image/bmp"
  of "tiff": "image/tiff"
  of "svg": "image/svg+xml"
  of "emf": "image/x-emf"
  of "wmf": "image/x-wmf"
  of "ico": "image/vnd.microsoft.icon"
  else: "application/octet-stream"

proc partNumAfter(path, marker: string): int =
  ## Trailing integer after the last marker occurrence, 0 when none.
  let at = path.rfind(marker)
  if at < 0: return 0
  var digits = ""
  var i = at + marker.len
  while i < path.len and path[i] in {'0' .. '9'}:
    digits.add path[i]
    inc i
  if digits == "": return 0
  try: parseInt(digits)
  except ValueError: 0

proc nextMediaNum(doc: XlsxDoc): int =
  var maxN = 0
  for m in doc.authoredMedia:
    maxN = max(maxN, m.num)
  for name in doc.rawParts.keys:
    if name.startsWith("xl/media/image"):
      maxN = max(maxN, partNumAfter(name, "image"))
  for owner, entries in doc.packageRels:
    discard owner
    for e in entries:
      if e.relType.endsWith("/image"):
        maxN = max(maxN, partNumAfter(e.target, "image"))
  maxN + 1

proc carriedDrawingPath(doc: XlsxDoc,
    s: XlsxWSheet): tuple[found: bool, path: string] =
  ## Resolve a carried sheet drawing part via package rels; found
  ## only when the part itself rides in rawParts ( mergeable).
  if s.drawingRid == "": return (false, "")
  let owner = "xl/worksheets/sheet" & $s.sheetId & ".xml"
  for e in doc.packageRels.getOrDefault(owner):
    if e.id == s.drawingRid:
      let path = joinPkgPath(owner, e.target)
      return (doc.rawParts.hasKey(path), path)
  (false, "")

proc addPicture*(doc: var XlsxDoc, sheet: string,
    pic: XlsxPicture): int =
  ## Author a picture anchored at a cell (excelize
  ## `AddPictureFromBytes` parity). Identical bytes+ext dedupe to one
  ## media part. Returns the assigned media number. Unsupported
  ## extensions, bad anchor cells, negative EMU values, and pictures
  ## on chartsheets fail loudly.
  let idx = doc.sheetIndex(sheet)
  if doc.sheets[idx].isChartSheet:
    raise newException(XlsxError, "cannot add a picture to a chartsheet")
  if pic.bytes.len == 0:
    raise newException(XlsxError, "picture bytes are empty")
  let ext = normalizePicExt(pic.ext, pic.bytes)
  let (col, row) = splitCellRef(pic.cell)
  discard (col, row)
  if pic.widthEmu < 0 or pic.heightEmu < 0 or pic.offsetXEmu < 0 or
      pic.offsetYEmu < 0:
    raise newException(XlsxError, "picture EMU values must not be negative")
  var stored = pic
  stored.ext = ext
  if stored.widthEmu == 0 or stored.heightEmu == 0:
    let (ok, w, h) = sniffImageSize(pic.bytes)
    if not ok:
      raise newException(XlsxError,
        "cannot determine picture size; set widthEmu/heightEmu")
    if stored.widthEmu == 0: stored.widthEmu = int64(w) * 9525
    if stored.heightEmu == 0: stored.heightEmu = int64(h) * 9525
  if doc.sheets[idx].drawingRid != "":
    let (found, _) = carriedDrawingPath(doc, doc.sheets[idx])
    if not found:
      raise newException(XlsxError,
        "cannot add picture: carried drawing part not found for sheet")
  var mediaNum = 0
  for m in doc.authoredMedia:
    if m.ext == ext and m.bytes == pic.bytes:
      mediaNum = m.num
      break
  if mediaNum == 0:
    mediaNum = doc.nextMediaNum()
    doc.authoredMedia.add XlsxMediaPart(num: mediaNum, ext: ext,
      bytes: pic.bytes)
  stored.mediaNum = mediaNum
  if stored.name == "":
    stored.name = "image" & $mediaNum & "." & ext
  doc.sheets[idx].pictures.add stored
  mediaNum

proc addPictureFromFile*(doc: var XlsxDoc, sheet, cell, path: string,
    ext = ""): int =
  ## File-backed `addPicture` (excelize `AddPicture` parity). The
  ## extension derives from the file name when `ext` is empty.
  var fh: File
  if not open(fh, path, fmRead):
    raise newException(XlsxError, "cannot open picture file: " & path)
  defer: close(fh)
  let size = getFileSize(fh).int
  var data = newSeq[byte](size)
  if size > 0 and readBytes(fh, data, 0, size) != size:
    raise newException(XlsxError, "short read: " & path)
  var useExt = ext
  if useExt == "":
    let dot = path.rfind('.')
    if dot >= 0: useExt = path[dot + 1 .. ^1]
  doc.addPicture(sheet, XlsxPicture(bytes: data, ext: useExt, cell: cell))

proc carriedSheetPartPath(doc: XlsxDoc, s: XlsxWSheet,
    rid: string): tuple[found: bool, path: string] =
  ## Resolve a sheet rel id to its carried part (found = in rawParts).
  if rid == "": return (false, "")
  let owner = "xl/worksheets/sheet" & $s.sheetId & ".xml"
  for e in doc.packageRels.getOrDefault(owner):
    if e.id == rid:
      let path = joinPkgPath(owner, e.target)
      return (doc.rawParts.hasKey(path), path)
  (false, "")

proc carriedCommentsPart(doc: XlsxDoc, s: XlsxWSheet): tuple[
    hasRel: bool, found: bool, path: string] =
  ## Carried `/comments` rel resolution: hasRel = rel exists,
  ## found = part also rides in rawParts (mergeable).
  let owner = "xl/worksheets/sheet" & $s.sheetId & ".xml"
  for e in doc.packageRels.getOrDefault(owner):
    if e.relType.endsWith("/comments"):
      let path = joinPkgPath(owner, e.target)
      return (true, doc.rawParts.hasKey(path), path)
  (false, false, "")

proc commentsNums(doc: XlsxDoc): Table[string, int] =
  ## Fresh comments part numbers per sheet name, skipping carried.
  var used = initTable[int, bool]()
  for name in doc.rawParts.keys:
    if name.startsWith("xl/comments/comment"):
      let n = partNumAfter(name, "comment")
      if n > 0: used[n] = true
  for owner, entries in doc.packageRels:
    discard owner
    for e in entries:
      if e.relType.endsWith("/comments"):
        let n = partNumAfter(e.target, "comment")
        if n > 0: used[n] = true
  var counter = 1
  for s in doc.sheets:
    if s.comments.len == 0 or s.isChartSheet: continue
    let (_, found, _) = carriedCommentsPart(doc, s)
    if found: continue
    while used.hasKey(counter): inc counter
    result[s.name] = counter
    used[counter] = true
    inc counter

proc vmlNums(doc: XlsxDoc): Table[string, int] =
  ## Fresh VML drawing part numbers per sheet name, skipping carried.
  var used = initTable[int, bool]()
  for name in doc.rawParts.keys:
    if name.startsWith("xl/drawings/vmlDrawing"):
      let n = partNumAfter(name, "vmlDrawing")
      if n > 0: used[n] = true
  for owner, entries in doc.packageRels:
    discard owner
    for e in entries:
      if e.relType.endsWith("/vmlDrawing"):
        let n = partNumAfter(e.target, "vmlDrawing")
        if n > 0: used[n] = true
  var counter = 1
  for s in doc.sheets:
    if s.comments.len == 0 or s.isChartSheet: continue
    let (found, _) = carriedSheetPartPath(doc, s, s.legacyDrawingRid)
    if found: continue
    while used.hasKey(counter): inc counter
    result[s.name] = counter
    used[counter] = true
    inc counter

proc addComment*(doc: var XlsxDoc, sheet: string, cell: string,
    comment: XlsxComment): int =
  ## Author a legacy comment at a cell (excelize `AddComment`
  ## parity). Returns the authored comment index on the sheet.
  ## Empty text, bad cells, chartsheets, and sheets whose carried
  ## comments/VML parts cannot be merged fail loudly.
  let idx = doc.sheetIndex(sheet)
  if doc.sheets[idx].isChartSheet:
    raise newException(XlsxError, "cannot add a comment to a chartsheet")
  if comment.text == "":
    raise newException(XlsxError, "comment text is empty")
  let (col, row) = splitCellRef(cell)
  let (_, cfound, _) = carriedCommentsPart(doc, doc.sheets[idx])
  let (hasCRel, _, _) = carriedCommentsPart(doc, doc.sheets[idx])
  if hasCRel and not cfound:
    raise newException(XlsxError,
      "cannot add comment: carried comments part not found")
  if doc.sheets[idx].legacyDrawingRid != "":
    let (vfound, _) = carriedSheetPartPath(doc, doc.sheets[idx],
      doc.sheets[idx].legacyDrawingRid)
    if not vfound:
      raise newException(XlsxError,
        "cannot add comment: carried VML drawing part not found")
  var stored = comment
  stored.cell = joinCellName(col, row)
  if stored.widthPt <= 0: stored.widthPt = 108.0
  if stored.heightPt <= 0: stored.heightPt = 59.25
  doc.sheets[idx].comments.add stored
  result = doc.sheets[idx].comments.len - 1

proc removeComment*(doc: var XlsxDoc, sheet, cell: string): int =
  ## Remove authored comments at one exact cell (canonical ref).
  ## Carried comments are not editable here; zero matches fail loudly.
  let idx = doc.sheetIndex(sheet)
  let (col, row) = splitCellRef(cell)
  let canon = joinCellName(col, row)
  var kept: seq[XlsxComment] = @[]
  for c in doc.sheets[idx].comments:
    if c.cell != canon: kept.add c
  result = doc.sheets[idx].comments.len - kept.len
  if result == 0:
    raise newException(XlsxError, "no such authored comment: " & canon)
  doc.sheets[idx].comments = kept

proc fnv1a64(data: string, seed: uint64): uint64 =
  result = seed
  for ch in data:
    result = result xor uint64(ch.byte)
    result = result * 1099511628211'u64

proc hex64(v: uint64): string =
  const digits = "0123456789ABCDEF"
  result = newString(16)
  for i in 0 ..< 16:
    result[15 - i] = digits[int((v shr uint64(i * 4)) and 0xF'u64)]

proc newGuid(doc: var XlsxDoc, seedStr: string): string =
  ## Deterministic GUID-shaped id from FNV hashes of the seed plus a
  ## doc counter, re-rolled on collision with known person/comment ids.
  var known = initTable[string, bool]()
  for p in doc.persons:
    known[p.id] = true
  for s in doc.sheets:
    for c in s.threadedComments:
      known[c.id] = true
      known[c.personId] = true
  while true:
    inc doc.guidCounter
    let material = seedStr & "|" & $doc.guidCounter
    let h1 = fnv1a64(material, 1469598103934665603'u64)
    let h2 = fnv1a64(material, 1099511628211'u64 xor 0x9E3779B97F4A7C15'u64)
    let hex = hex64(h1) & hex64(h2)
    let cand = "{" & hex[0 ..< 8] & "-" & hex[8 ..< 12] & "-" &
      hex[12 ..< 16] & "-" & hex[16 ..< 20] & "-" & hex[20 ..< 32] & "}"
    if not known.hasKey(cand):
      return cand

proc carriedThreadedPart(doc: XlsxDoc, s: XlsxWSheet): tuple[
    hasRel: bool, found: bool, path: string] =
  ## Carried `/threadedComment` rel resolution (mergeable when found).
  let owner = "xl/worksheets/sheet" & $s.sheetId & ".xml"
  for e in doc.packageRels.getOrDefault(owner):
    if e.relType.endsWith("/threadedComment"):
      let path = joinPkgPath(owner, e.target)
      return (true, doc.rawParts.hasKey(path), path)
  (false, false, "")

proc threadedNums(doc: XlsxDoc): Table[string, int] =
  ## Fresh threadedComments part numbers per sheet name, skipping carried.
  var used = initTable[int, bool]()
  for name in doc.rawParts.keys:
    if name.startsWith("xl/threadedComments/threadedComment"):
      let n = partNumAfter(name, "threadedComment")
      if n > 0: used[n] = true
  for owner, entries in doc.packageRels:
    discard owner
    for e in entries:
      if e.relType.endsWith("/threadedComment"):
        let n = partNumAfter(e.target, "threadedComment")
        if n > 0: used[n] = true
  var counter = 1
  for s in doc.sheets:
    if s.threadedComments.len == 0 or s.isChartSheet: continue
    let (_, found, _) = carriedThreadedPart(doc, s)
    if found: continue
    while used.hasKey(counter): inc counter
    result[s.name] = counter
    used[counter] = true
    inc counter

proc addThreadedComment*(doc: var XlsxDoc, sheet: string, cell: string,
    c: XlsxThreadedComment): int =
  ## Author a threaded comment (excelize threaded-comment parity):
  ## resolves/creates the person by display name, assigns GUIDs.
  ## Empty text, bad cells, chartsheets, and unmergeable carried
  ## threaded parts fail loudly. Returns the authored index.
  let idx = doc.sheetIndex(sheet)
  if doc.sheets[idx].isChartSheet:
    raise newException(XlsxError,
      "cannot add a threaded comment to a chartsheet")
  if c.text == "":
    raise newException(XlsxError, "threaded comment text is empty")
  let (col, row) = splitCellRef(cell)
  let (hasRel, found, _) = carriedThreadedPart(doc, doc.sheets[idx])
  if hasRel and not found:
    raise newException(XlsxError,
      "cannot add threaded comment: carried part not found")
  var personId = ""
  for p in doc.persons:
    if p.displayName == c.author:
      personId = p.id
      break
  if personId == "":
    personId = doc.newGuid("person|" & c.author)
    doc.persons.add XlsxPerson(id: personId, displayName: c.author)
  var stored = c
  stored.`ref` = joinCellName(col, row)
  stored.personId = personId
  stored.id = doc.newGuid(personId & "|" & stored.`ref` & "|" & c.text)
  doc.sheets[idx].threadedComments.add stored
  result = doc.sheets[idx].threadedComments.len - 1

proc sheetUsedRelIds(doc: XlsxDoc, s: XlsxWSheet): Table[string, bool]
proc allocPrefixedRelId(used: var Table[string, bool],
    prefix: string): string

proc sheetThreadedRelId(doc: XlsxDoc, s: XlsxWSheet): string =
  var used = sheetUsedRelIds(doc, s)
  allocPrefixedRelId(used, "rIdTC")

proc addSparklineGroup*(doc: var XlsxDoc, sheet: string,
    group: XlsxSparklineGroup) =
  ## Author a sparkline group (excelize `AddSparkline` parity).
  ## Data/sqref must be bounded ranges (optional sheet qualifier is
  ## preserved as written); chartsheets fail loudly.
  let idx = doc.sheetIndex(sheet)
  if doc.sheets[idx].isChartSheet:
    raise newException(XlsxError,
      "cannot add sparklines to a chartsheet")
  if group.sparkType notin ["", "line", "col", "winloss"]:
    raise newException(XlsxError,
      "unknown sparkline type: " & group.sparkType)
  if group.sparklines.len == 0:
    raise newException(XlsxError, "sparkline group needs sparklines")
  proc checkRef(r: string, what: string) =
    var rr = r
    let bang = rr.rfind('!')
    if bang >= 0: rr = rr[bang + 1 .. ^1]
    discard parseMergeBounds(rr, what)
  for sp in group.sparklines:
    if sp.dataRef == "":
      raise newException(XlsxError, "sparkline data ref is empty")
    if sp.sqref == "":
      raise newException(XlsxError, "sparkline sqref is empty")
    checkRef(sp.dataRef, "addSparklineGroup")
    for tok in sp.sqref.split(' '):
      if tok != "": checkRef(tok, "addSparklineGroup")
  if group.dateRef != "":
    checkRef(group.dateRef, "addSparklineGroup")
  doc.sheets[idx].sparklines.add group

proc canonRefStr(fc, fr, lc, lr: int): string ## forward (W4g section)

proc nextPivotPartNum(doc: XlsxDoc, partPrefix, marker: string,
    fieldSel: proc(t: XlsxPivotTable): int): int =
  ## Next free pivot part number past authored tables and carried
  ## parts/rel targets under `partPrefix` (e.g. "xl/pivotCache/").
  var maxN = 0
  for s in doc.sheets:
    for p in s.pivots:
      maxN = max(maxN, fieldSel(p))
  for name in doc.rawParts.keys:
    if name.startsWith(partPrefix):
      maxN = max(maxN, partNumAfter(name, marker))
  for owner, entries in doc.packageRels:
    discard owner
    for e in entries:
      if e.target.contains(partPrefix):
        maxN = max(maxN, partNumAfter(e.target, marker))
  maxN + 1

proc addPivotTable*(doc: var XlsxDoc, sheet: string,
    opts: XlsxPivotOptions): int =
  ## Author a pivot table over a same-sheet range (subset of
  ## excelize `AddPivotTable`: row/col/filter/data fields by header
  ## name, no filters/grouping/calculated fields). Generates cache
  ## definition+records and table definition parts at save with
  ## `refreshOnLoad`, so hosts rebuild layout from the source range.
  ## Returns the assigned cacheId. Bad ranges/fields, overlaps,
  ## duplicates, and non-numeric measure values fail loudly.
  let idx = doc.sheetIndex(sheet)
  if doc.sheets[idx].isChartSheet:
    raise newException(XlsxError, "cannot add a pivot table to a chartsheet")
  let sheetName = doc.sheets[idx].name
  proc stripQualifier(r: string, what: string): string =
    let bang = r.rfind('!')
    if bang < 0: return r
    var spec = r[0 ..< bang]
    if spec.startsWith("'") and spec.endsWith("'") and spec.len >= 2:
      spec = spec[1 ..< spec.len - 1].replace("''", "'")
    if spec.cmpIgnoreCase(sheetName) != 0:
      raise newException(XlsxError,
        what & " must be on the pivot sheet: " & r)
    r[bang + 1 .. ^1]
  let dataRef = stripQualifier(opts.dataRange, "addPivotTable dataRange")
  let pivotRef = stripQualifier(opts.pivotRange, "addPivotTable pivotRange")
  let (dfc, dfr, dlc, dlr) = parseMergeBounds(dataRef, "addPivotTable")
  let (pfc, pfr, plc, plr) = parseMergeBounds(pivotRef, "addPivotTable")
  if dlr - dfr + 1 < 2:
    raise newException(XlsxError,
      "pivot data range needs a header row and one data row: " & dataRef)
  if dfc <= plc and dlc >= pfc and dfr <= plr and dlr >= pfr:
    raise newException(XlsxError,
      "pivot table range overlaps its data range")
  var headers: seq[string] = @[]
  for col in dfc .. dlc:
    let key = cellKey(col, dfr)
    if not doc.sheets[idx].cells.hasKey(key) or
        doc.sheets[idx].cells[key].kind != wckString or
        doc.sheets[idx].cells[key].strVal == "":
      raise newException(XlsxError,
        "pivot header cell must be a non-empty string: " &
        joinCellName(col, dfr))
    let hn = doc.sheets[idx].cells[key].strVal
    for existing in headers:
      if existing.cmpIgnoreCase(hn) == 0:
        raise newException(XlsxError, "duplicate pivot header: " & hn)
    headers.add hn
  proc fieldIndex(name: string): int =
    for i, hn in headers:
      if hn.cmpIgnoreCase(name) == 0: return i
    raise newException(XlsxError, "unknown pivot field: " & name)
  if opts.dataFields.len == 0:
    raise newException(XlsxError, "pivot table needs data fields")
  var usedFields = initTable[int, bool]()
  proc claimField(name: string) =
    let fi = fieldIndex(name)
    if usedFields.hasKey(fi):
      raise newException(XlsxError, "pivot field used twice: " & name)
    usedFields[fi] = true
  for nm in opts.rowFields: claimField(nm)
  for nm in opts.colFields: claimField(nm)
  for nm in opts.filterFields: claimField(nm)
  const numericSubs = ["sum", "average", "min", "max", "product",
    "countnums", "stddev", "stddevp", "var", "varp"]
  const allSubs = ["sum", "count", "average", "min", "max", "product",
    "countnums", "stddev", "stddevp", "var", "varp"]
  for df in opts.dataFields:
    claimField(df.field)
    let sub = (if df.subtotal == "": "sum" else: df.subtotal.toLowerAscii())
    if sub notin allSubs:
      raise newException(XlsxError, "unknown pivot subtotal: " & df.subtotal)
    if sub in numericSubs:
      let fi = fieldIndex(df.field)
      let col = dfc + fi
      for row in dfr + 1 .. dlr:
        let key = cellKey(col, row)
        if not doc.sheets[idx].cells.hasKey(key): continue
        let cell = doc.sheets[idx].cells[key]
        if cell.kind == wckString and cell.strVal != "":
          raise newException(XlsxError,
            "pivot data field " & df.field &
            " needs numeric values: " & joinCellName(col, row))
        if cell.kind == wckBool or cell.kind == wckError:
          raise newException(XlsxError,
            "pivot data field " & df.field &
            " needs numeric values: " & joinCellName(col, row))
  let defNum = doc.nextPivotPartNum("xl/pivotCache/pivotCacheDefinition",
    "pivotCacheDefinition", proc(t: XlsxPivotTable): int = t.defNum)
  let tableNum = doc.nextPivotPartNum("xl/pivotTables/pivotTable",
    "pivotTable", proc(t: XlsxPivotTable): int = t.tableNum)
  var cacheId = 0
  for pc in doc.pivotCaches:
    cacheId = max(cacheId, pc.cacheId + 1)
  for s in doc.sheets:
    for p in s.pivots:
      cacheId = max(cacheId, p.cacheId + 1)
  var stored = opts
  stored.dataRange = canonRefStr(dfc, dfr, dlc, dlr)
  stored.pivotRange = canonRefStr(pfc, pfr, plc, plr)
  let pname = if stored.name != "": stored.name else: "PivotTable" & $tableNum
  for s in doc.sheets:
    for p in s.pivots:
      if p.name.cmpIgnoreCase(pname) == 0:
        raise newException(XlsxError, "duplicate pivot table name: " & pname)
  stored.name = pname
  doc.sheets[idx].pivots.add XlsxPivotTable(sheet: doc.sheets[idx].name,
    name: pname, cacheId: cacheId, defNum: defNum, tableNum: tableNum,
    options: stored, headers: headers)
  cacheId

proc removePivotTable*(doc: var XlsxDoc, sheet, name: string): int =
  ## Remove one authored pivot table by name from a sheet. Carried
  ## pivots are not removable here (their parts ride verbatim).
  let idx = doc.sheetIndex(sheet)
  var kept: seq[XlsxPivotTable] = @[]
  for p in doc.sheets[idx].pivots:
    if p.name.cmpIgnoreCase(name) != 0: kept.add p
  result = doc.sheets[idx].pivots.len - kept.len
  if result == 0:
    raise newException(XlsxError, "no such authored pivot table: " & name)
  doc.sheets[idx].pivots = kept

proc nextChartNum(doc: XlsxDoc): int =
  ## Next free chart part number past authored charts and carried
  ## chart parts/rel targets.
  var maxN = 0
  for s in doc.sheets:
    for c in s.charts:
      maxN = max(maxN, c.chartNum)
  for name in doc.rawParts.keys:
    if name.startsWith("xl/charts/chart"):
      maxN = max(maxN, partNumAfter(name, "chart"))
  for owner, entries in doc.packageRels:
    discard owner
    for e in entries:
      if e.relType.endsWith("/chart"):
        maxN = max(maxN, partNumAfter(e.target, "chart"))
  maxN + 1

proc addChart*(doc: var XlsxDoc, sheet: string, ch: XlsxChart): int =
  ## Author a chart over a same-sheet data range (line/bar/col/area
  ## subset). Series names come from the header row, categories from
  ## the first column (or `categoriesRange`), values must be numeric
  ## or blank. Returns the assigned chart part number.
  let idx = doc.sheetIndex(sheet)
  if doc.sheets[idx].isChartSheet:
    raise newException(XlsxError, "cannot add a chart to a chartsheet")
  if ch.chartType notin ["line", "bar", "col", "area"]:
    raise newException(XlsxError, "unknown chart type: " & ch.chartType)
  let sheetName = doc.sheets[idx].name
  proc stripQualifier(r: string, what: string): string =
    let bang = r.rfind('!')
    if bang < 0: return r
    var spec = r[0 ..< bang]
    if spec.startsWith("'") and spec.endsWith("'") and spec.len >= 2:
      spec = spec[1 ..< spec.len - 1].replace("''", "'")
    if spec.cmpIgnoreCase(sheetName) != 0:
      raise newException(XlsxError,
        what & " must be on the chart sheet: " & r)
    r[bang + 1 .. ^1]
  let dataRef = stripQualifier(ch.dataRange, "addChart dataRange")
  let (dfc, dfr, dlc, dlr) = parseMergeBounds(dataRef, "addChart")
  if dlc - dfc + 1 < 2:
    raise newException(XlsxError,
      "chart data range needs a category column and a value column")
  if dlr - dfr + 1 < 2:
    raise newException(XlsxError,
      "chart data range needs a header row and one data row")
  var catRef = ""
  if ch.categoriesRange != "":
    catRef = stripQualifier(ch.categoriesRange, "addChart categoriesRange")
    let (cfc, cfr, clc, clr) = parseMergeBounds(catRef, "addChart")
    discard (cfc, clc)
    if clr - cfr + 1 != dlr - dfr:
      raise newException(XlsxError,
        "chart categories row count must match data rows")
  discard catRef
  let (fcCol, fcRow) = splitCellRef(ch.fromCell)
  let (tcCol, tcRow) = splitCellRef(ch.toCell)
  if tcCol < fcCol or tcRow < fcRow:
    raise newException(XlsxError, "chart toCell is above/left of fromCell")
  for col in dfc + 1 .. dlc:
    let key = cellKey(col, dfr)
    if not doc.sheets[idx].cells.hasKey(key) or
        doc.sheets[idx].cells[key].kind != wckString or
        doc.sheets[idx].cells[key].strVal == "":
      raise newException(XlsxError,
        "chart series header must be a non-empty string: " &
        joinCellName(col, dfr))
    for row in dfr + 1 .. dlr:
      let vkey = cellKey(col, row)
      if not doc.sheets[idx].cells.hasKey(vkey): continue
      let cell = doc.sheets[idx].cells[vkey]
      let bad = (cell.kind == wckString and cell.strVal != "") or
        cell.kind == wckBool or cell.kind == wckError or
        (cell.kind == wckFormula and cell.cachedKind == "str") or
        (cell.kind == wckFormula and cell.cachedKind == "e")
      if bad:
        raise newException(XlsxError,
          "chart values must be numeric: " & joinCellName(col, row))
  var stored = ch
  stored.dataRange = canonRefStr(dfc, dfr, dlc, dlr)
  stored.categoriesRange = catRef
  stored.fromCell = joinCellName(fcCol, fcRow)
  stored.toCell = joinCellName(tcCol, tcRow)
  stored.chartNum = doc.nextChartNum()
  doc.sheets[idx].charts.add stored
  stored.chartNum

# ------------------------------------------------------- W3: styles

func builtinNumFmtId(code: string): int =
  ## Builtin format-code id, or -1 when custom. First code wins (codes
  ## are unique across the builtin table in practice).
  for id in 0 .. 200:
    if builtinFmtCode(id) == code: return id
  -1

func colorToHex(c: Color): string =
  ## Resolved color to `RRGGBB` (opaque) or `AARRGGBB` (translucent).
  ## Caller guarantees `c.valid`.
  let r = max(0, min(255, int(c.r * 255.0 + 0.5)))
  let g = max(0, min(255, int(c.g * 255.0 + 0.5)))
  let b = max(0, min(255, int(c.b * 255.0 + 0.5)))
  if c.a >= 1.0:
    result = toHex(r, 2) & toHex(g, 2) & toHex(b, 2)
  else:
    let a = max(0, min(255, int(c.a * 255.0 + 0.5)))
    result = toHex(a, 2) & toHex(r, 2) & toHex(g, 2) & toHex(b, 2)

func rgbColorSpec*(rgb: string): XlsxColorSpec =
  ## Raw rgb color spec (6-digit `RRGGBB` or 8-digit `AARRGGBB`).
  XlsxColorSpec(kind: "rgb", rgb: rgb)

func themeColorSpec*(theme: int, tint = 0.0): XlsxColorSpec =
  ## Theme color spec (theme index plus optional tint).
  XlsxColorSpec(kind: "theme", theme: theme, tint: tint)

func indexedColorSpec*(indexed: int): XlsxColorSpec =
  ## Legacy indexed-palette color spec.
  XlsxColorSpec(kind: "indexed", indexed: indexed)

func autoColorSpec*(): XlsxColorSpec =
  ## Automatic color spec (`auto="1"`).
  XlsxColorSpec(kind: "auto")

proc checkGradientFill(fl: XlsxFill) =
  ## Gradient authoring validation shared by `addStyle` and
  ## `newConditionalStyle`: explicit stops are self-describing;
  ## shading-variant fills need a known variant with matching stop
  ## colors. Anything else would emit geometry we cannot reconstruct.
  if fl.kind != "gradient": return
  if fl.gradientStops.len > 0: return
  if fl.shading < 0 or fl.shading >= GradientVariants.len:
    raise newException(XlsxError,
      "gradient fill needs a shading variant or explicit stops")
  let want = GradientVariants[fl.shading][6]
  if fl.gradientColors.len != want:
    raise newException(XlsxError,
      "gradient fill needs " & $want & " stop colors for shading " &
      "variant " & $fl.shading & ", got " & $fl.gradientColors.len)

proc numFmtIdFor(doc: var XlsxDoc, code: string): int =
  ## Custom codes allocate ids from 164 up, deduped by code string.
  ## Allocation stays above every id already claimed (open-edit sources
  ## may carry sparse custom ids, where `164 + count` could collide).
  if code == "": return 0
  let builtin = builtinNumFmtId(code)
  if builtin >= 0: return builtin
  if doc.styleNumFmtIds.hasKey(code):
    return doc.styleNumFmtIds[code]
  var maxId = 163
  for usedId in doc.styleNumFmtIds.values:
    maxId = max(maxId, usedId)
  result = maxId + 1
  doc.styleNumFmtIds[code] = result
  doc.styleNumFmtOrder.add code

proc addStyle*(doc: var XlsxDoc, s: XlsxCellStyle): int =
  ## Intern a cell style, returning its `cellXfs` index (>= 1; index 0
  ## stays reserved for unstyled cells, so even an empty style yields a
  ## nonzero index and formatted views like TRUE/FALSE apply).
  ## Component tables dedupe structurally (including against the seeded
  ## defaults); `cellXfs` records dedupe among appended entries only.
  ## Gradient fills validate via `checkGradientFill`.
  if s.hasFill:
    checkGradientFill(s.fill)
  let numFmtId = doc.numFmtIdFor(s.numFmtCode)
  var fontId = -1
  if s.hasFont:
    let at = doc.styleFonts.find(s.font)
    if at >= 0: fontId = at
    else:
      fontId = doc.styleFonts.len
      doc.styleFonts.add s.font
  var fillId = -1
  if s.hasFill:
    let at = doc.styleFills.find(s.fill)
    if at >= 0: fillId = at
    else:
      fillId = doc.styleFills.len
      doc.styleFills.add s.fill
  var borderId = -1
  if s.hasBorder:
    let at = doc.styleBorders.find(s.border)
    if at >= 0: borderId = at
    else:
      borderId = doc.styleBorders.len
      doc.styleBorders.add s.border
  var xf = XlsxXf(numFmtId: numFmtId, fontId: fontId, fillId: fillId,
    borderId: borderId, xfId: 0)
  if s.numFmtCode != "":
    xf.hasApplyNumberFormat = true
    xf.applyNumberFormat = true
  if s.hasFont:
    xf.hasApplyFont = true
    xf.applyFont = true
  if s.hasFill:
    xf.hasApplyFill = true
    xf.applyFill = true
  if s.hasBorder:
    xf.hasApplyBorder = true
    xf.applyBorder = true
  if s.hasAlignment:
    xf.hasApplyAlignment = true
    xf.applyAlignment = true
    xf.hasAlignment = true
    xf.alignment = s.alignment
  if s.hasProtection:
    xf.hasApplyProtection = true
    xf.applyProtection = true
    xf.hasProtection = true
    xf.protection = s.protection
  if s.hasQuotePrefix:
    xf.hasQuotePrefix = true
    xf.quotePrefix = s.quotePrefix
  if s.hasPivotButton:
    xf.hasPivotButton = true
    xf.pivotButton = s.pivotButton
  for i in 1 ..< doc.styleXfs.len:
    if doc.styleXfs[i] == xf: return i
  result = doc.styleXfs.len
  doc.styleXfs.add xf

proc setCellStyle*(doc: var XlsxDoc, sheet, cellRef: string, idx: int) =
  ## Assign a `cellXfs` index to an existing cell. Absent cells and
  ## out-of-range indices fail loudly (style-first workflows set the
  ## value, then the style).
  if idx < 0 or idx >= doc.styleXfs.len:
    raise newException(XlsxError,
      "style index out of range: " & $idx)
  let si = doc.sheetIndex(sheet)
  let (col, row) = splitCellRef(cellRef)
  let key = cellKey(col, row)
  if not doc.sheets[si].cells.hasKey(key):
    raise newException(XlsxError,
      "no such cell for style: " & cellRef)
  var cell = doc.sheets[si].cells[key]
  cell.styleIdx = idx
  doc.sheets[si].cells[key] = cell

proc setRangeStyle*(doc: var XlsxDoc, sheet, fromRef, toRef: string,
    idx: int) =
  ## Assign a style to every existing cell in a rectangular range.
  ## Missing cells fail loudly (no phantom cells are authored).
  if idx < 0 or idx >= doc.styleXfs.len:
    raise newException(XlsxError,
      "style index out of range: " & $idx)
  let si = doc.sheetIndex(sheet)
  let (firstCol, firstRow) = splitCellRef(fromRef)
  let (lastCol, lastRow) = splitCellRef(toRef)
  let loCol = min(firstCol, lastCol)
  let hiCol = max(firstCol, lastCol)
  let loRow = min(firstRow, lastRow)
  let hiRow = max(firstRow, lastRow)
  for row in loRow .. hiRow:
    for col in loCol .. hiCol:
      let key = cellKey(col, row)
      if not doc.sheets[si].cells.hasKey(key):
        raise newException(XlsxError,
          "no such cell for style: " & joinCellName(col, row))
  for row in loRow .. hiRow:
    for col in loCol .. hiCol:
      let key = cellKey(col, row)
      var cell = doc.sheets[si].cells[key]
      cell.styleIdx = idx
      doc.sheets[si].cells[key] = cell

# ------------------------------------------------------- W3+: CF/DV/row/col

proc newConditionalStyle*(doc: var XlsxDoc, s: XlsxCellStyle): int =
  ## Intern a differential style (`dxf`) from cell-style components,
  ## returning its index for `XlsxCfRule.dxfId` (excelize
  ## `NewConditionalStyle` parity). Components dedupe structurally;
  ## a number-format code allocates a custom id like `addStyle`.
  var dxf = XlsxDxf()
  if s.hasFont:
    dxf.hasFont = true
    dxf.font = s.font
  if s.hasFill:
    checkGradientFill(s.fill)
    dxf.hasFill = true
    dxf.fill = s.fill
  if s.hasBorder:
    dxf.hasBorder = true
    dxf.border = s.border
  if s.hasAlignment:
    dxf.hasAlignment = true
    dxf.alignment = s.alignment
  if s.hasProtection:
    dxf.hasProtection = true
    dxf.protection = s.protection
  if s.numFmtCode != "":
    dxf.hasNumFmt = true
    dxf.numFmtId = doc.numFmtIdFor(s.numFmtCode)
    dxf.numFmtCode = s.numFmtCode
  for i, d in doc.styleDxfs:
    if d == dxf: return i
  result = doc.styleDxfs.len
  doc.styleDxfs.add dxf

proc checkSqref(refStr, what: string) =
  ## Space-separated range list validation (CF/DV `sqref` shape).
  if refStr == "":
    raise newException(XlsxError, what & " range is empty")
  for part in refStr.split(' '):
    if part == "": continue
    discard parseMergeBounds(part, what)

proc addConditionalFormat*(doc: var XlsxDoc, sheet, rangeRef: string,
    rules: seq[XlsxCfRule]) =
  ## Attach conditional-formatting rules to a range (excelize
  ## `SetConditionalFormat` parity). Unknown rule types and dangling
  ## `dxfId`s fail loudly. Rules with `priority <= 0` get the next
  ## free workbook-wide priority in order.
  checkSqref(rangeRef, "addConditionalFormat")
  if rules.len == 0:
    raise newException(XlsxError, "conditional format needs rules")
  let idx = doc.sheetIndex(sheet)
  const knownTypes = ["cellIs", "expression", "text", "timePeriod",
    "top10", "aboveAverage", "colorScale", "dataBar", "iconSet"]
  for r in rules:
    if r.cfType notin knownTypes:
      raise newException(XlsxError,
        "unknown conditional format rule type: " & r.cfType)
    if r.dxfId < -1 or r.dxfId >= doc.styleDxfs.len:
      raise newException(XlsxError,
        "conditional format dxfId out of range: " & $r.dxfId)
  var nextPrio = 1
  for sh in doc.sheets:
    for b in sh.conditionalFormats:
      for r in b.rules:
        nextPrio = max(nextPrio, r.priority + 1)
  var stored = rules
  for r in stored.mitems:
    if r.priority <= 0: r.priority = nextPrio
    nextPrio = max(nextPrio, r.priority + 1)
  doc.sheets[idx].conditionalFormats.add(
    XlsxConditionalFormatting(sqref: rangeRef, rules: stored))

proc unsetConditionalFormat*(doc: var XlsxDoc, sheet,
    rangeRef: string): bool =
  ## Remove every conditional-formatting block for one exact sqref.
  ## Returns false when nothing matched (no error, like excelize).
  let idx = doc.sheetIndex(sheet)
  var kept: seq[XlsxConditionalFormatting] = @[]
  for b in doc.sheets[idx].conditionalFormats:
    if b.sqref != rangeRef: kept.add b
  result = kept.len != doc.sheets[idx].conditionalFormats.len
  doc.sheets[idx].conditionalFormats = kept

proc addDataValidation*(doc: var XlsxDoc, sheet: string,
    dv: XlsxDataValidation) =
  ## Attach one data-validation rule (excelize `AddDataValidation`
  ## parity). Unknown types, missing `formula1`, and `between` rules
  ## without `formula2` fail loudly.
  checkSqref(dv.sqref, "addDataValidation")
  const knownTypes = ["", "none", "whole", "decimal", "list", "date",
    "time", "textLength", "custom"]
  if dv.dvType notin knownTypes:
    raise newException(XlsxError, "unknown data validation type: " &
      dv.dvType)
  if dv.dvType notin ["", "none"] and dv.formula1 == "":
    raise newException(XlsxError, "data validation needs formula1")
  if dv.operator in ["between", "notBetween"] and dv.formula2 == "":
    raise newException(XlsxError,
      "data validation operator " & dv.operator & " needs formula2")
  let idx = doc.sheetIndex(sheet)
  doc.sheets[idx].dataValidations.add dv

proc setRowStyle*(doc: var XlsxDoc, sheet: string, startRow,
    endRow, styleIdx: int) =
  ## Style whole rows (excelize `SetRowStyle` parity): records the row
  ## `s`/`customFormat` attrs and overwrites existing cells in those
  ## rows. Rows without cells still emit styled empty row elements.
  if styleIdx < 0 or styleIdx >= doc.styleXfs.len:
    raise newException(XlsxError,
      "style index out of range: " & $styleIdx)
  let lo = min(startRow, endRow)
  let hi = max(startRow, endRow)
  if lo < 1 or hi > XlsxMaxRows:
    raise newException(XlsxError,
      "row range out of range: " & $startRow & "-" & $endRow)
  let idx = doc.sheetIndex(sheet)
  for row in lo .. hi:
    doc.sheets[idx].rowStyleIdxs[row] = styleIdx
    doc.sheets[idx].rowCustomFormat[row] = true
  for key, cell in doc.sheets[idx].cells.mpairs:
    let (_, row) = keyColRow(key)
    if row >= lo and row <= hi:
      cell.styleIdx = styleIdx

proc setColStyle*(doc: var XlsxDoc, sheet: string, minCol, maxCol,
    styleIdx: int) =
  ## Style whole columns (excelize `SetColStyle` parity): appends a
  ## `<col>` entry carrying the style (append/last-wins like the W2
  ## geometry setters) and overwrites existing cells in those columns.
  if styleIdx < 0 or styleIdx >= doc.styleXfs.len:
    raise newException(XlsxError,
      "style index out of range: " & $styleIdx)
  if minCol < 1 or maxCol < 1 or minCol > XlsxMaxCols or
      maxCol > XlsxMaxCols or minCol > maxCol:
    raise newException(XlsxError,
      "column range out of range: " & $minCol & "-" & $maxCol)
  let idx = doc.sheetIndex(sheet)
  doc.sheets[idx].cols.add XlsxCol(min: minCol, max: maxCol,
    styleIdx: styleIdx, hasStyle: true)
  for key, cell in doc.sheets[idx].cells.mpairs:
    let (col, _) = keyColRow(key)
    if col >= minCol and col <= maxCol:
      cell.styleIdx = styleIdx

# ------------------------------------------------------- W3+: edit ops (P3)

proc rebuildSheetIdx(doc: var XlsxDoc) =
  doc.sheetIdx = initTable[string, int]()
  for i, s in doc.sheets:
    doc.sheetIdx[s.name.toLowerAscii()] = i

proc clearCell*(doc: var XlsxDoc, sheet, cellRef: string) =
  ## Remove one cell (value, formula, style). Absent cells and
  ## unknown sheets fail loudly. The interned SST entry stays (it is
  ## unreferenced); `sstTotal` decrements for string cells.
  let si = doc.sheetIndex(sheet)
  let (col, row) = splitCellRef(cellRef)
  let key = cellKey(col, row)
  if not doc.sheets[si].cells.hasKey(key):
    raise newException(XlsxError, "no such cell to clear: " & cellRef)
  if doc.sheets[si].cells[key].kind == wckString and doc.sstTotal > 0:
    dec doc.sstTotal
  doc.dirtyCells[$doc.sheets[si].sheetId & "!" &
    joinCellName(col, row)] = true
  doc.sheets[si].cells.del(key)

proc removeMerge*(doc: var XlsxDoc, sheet, mergeRef: string) =
  ## Remove a merged range by bounds (any corner spelling). Cell
  ## values in the range stay. Absent merges fail loudly.
  let (firstCol, firstRow, lastCol, lastRow) =
    parseMergeBounds(mergeRef, "removeMerge")
  let si = doc.sheetIndex(sheet)
  var kept: seq[XlsxMerge] = @[]
  var removed = false
  for m in doc.sheets[si].merges:
    if m.firstCol == firstCol and m.firstRow == firstRow and
        m.lastCol == lastCol and m.lastRow == lastRow:
      removed = true
    else:
      kept.add m
  if not removed:
    raise newException(XlsxError, "no such merge range: " & mergeRef)
  doc.sheets[si].merges = kept

proc removeHyperlink*(doc: var XlsxDoc, sheet, cellRef: string): int =
  ## Remove every hyperlink stored under one exact ref (cell or range
  ## spelling as authored). Returns the count removed; zero matches
  ## fail loudly.
  let si = doc.sheetIndex(sheet)
  var kept: seq[XlsxHyperlink] = @[]
  for h in doc.sheets[si].hyperlinks:
    if h.cell != cellRef: kept.add h
  result = doc.sheets[si].hyperlinks.len - kept.len
  if result == 0:
    raise newException(XlsxError, "no such hyperlink: " & cellRef)
  doc.sheets[si].hyperlinks = kept

proc removeSheet*(doc: var XlsxDoc, sheet: string) =
  ## Remove a sheet by name. Sheet-scoped defined names and the
  ## sheet's carried relationships drop with it; parts owned by the
  ## sheet (drawings/tables) stay in `rawParts` orphaned (hosts
  ## ignore unreferenced parts). Removing the last sheet, or an
  ## unknown sheet, fails loudly. `activeTab` follows the previously
  ## active sheet, or resets to 0 when it was removed.
  let idx = doc.sheetIndex(sheet)
  if doc.sheets.len <= 1:
    raise newException(XlsxError, "cannot remove the only sheet")
  var activeName = ""
  var hasActive = false
  if doc.bookViews.len > 0 and doc.bookViews[0].hasActiveTab and
      doc.bookViews[0].activeTab >= 0 and
      doc.bookViews[0].activeTab < doc.sheets.len:
    hasActive = true
    activeName = doc.sheets[doc.bookViews[0].activeTab].name
  let removed = doc.sheets[idx]
  var kept: seq[XlsxWSheet] = @[]
  for i, s in doc.sheets:
    if i != idx: kept.add s
  doc.sheets = kept
  doc.rebuildSheetIdx()
  var names: seq[XlsxDefinedName] = @[]
  for dn in doc.definedNames:
    if dn.scope.cmpIgnoreCase(removed.name) != 0:
      names.add dn
  doc.definedNames = names
  doc.packageRels.del(if removed.isChartSheet: removed.chartPart
    else: "xl/worksheets/sheet" & $removed.sheetId & ".xml")
  if hasActive:
    doc.bookViews[0].activeTab = if activeName == removed.name: 0
      else: doc.sheetIdx[activeName.toLowerAscii()]
    for i, s in doc.sheets.mpairs:
      if s.views.len > 0:
        s.views[0].tabSelected = i == doc.bookViews[0].activeTab

proc renameSheet*(doc: var XlsxDoc, sheet, newName: string) =
  ## Rename a sheet. Sheet-scoped defined names follow; internal
  ## hyperlink locations pointing at the old name (plain or quoted
  ## prefix) rewrite to the new name. Formula/defined-name *text*
  ## references are not rewritten (documented limitation). Blank,
  ## forbidden, overlong, and duplicate names fail loudly.
  checkSheetName(newName)
  let idx = doc.sheetIndex(sheet)
  let oldName = doc.sheets[idx].name
  for i, s in doc.sheets:
    if i != idx and s.name.cmpIgnoreCase(newName) == 0:
      raise newException(XlsxError, "duplicate sheet name: " & newName)
  doc.sheets[idx].name = newName
  doc.rebuildSheetIdx()
  for dn in doc.definedNames.mitems:
    if dn.scope.cmpIgnoreCase(oldName) == 0:
      dn.scope = newName
  let oldQuoted = "'" & oldName.replace("'", "''") & "'!"
  let newQuoted = "'" & newName.replace("'", "''") & "'!"
  let oldPlain = oldName & "!"
  let newPlain = newName & "!"
  for s in doc.sheets.mitems:
    for h in s.hyperlinks.mitems:
      if h.location.startsWith(oldQuoted):
        h.location = newQuoted & h.location[oldQuoted.len .. ^1]
      elif h.location.startsWith(oldPlain):
        h.location = newPlain & h.location[oldPlain.len .. ^1]

proc moveSheet*(doc: var XlsxDoc, sheet: string, newIndex: int) =
  ## Reorder a sheet to a 0-based workbook position. `activeTab`
  ## follows the previously active sheet. Defined-name sheet scope
  ## is name-based and needs no adjustment (localSheetId recomputes
  ## at write time). Out-of-range positions fail loudly.
  let idx = doc.sheetIndex(sheet)
  if newIndex < 0 or newIndex >= doc.sheets.len:
    raise newException(XlsxError,
      "sheet position out of range: " & $newIndex)
  if newIndex == idx: return
  var activeName = ""
  var hasActive = false
  if doc.bookViews.len > 0 and doc.bookViews[0].hasActiveTab and
      doc.bookViews[0].activeTab >= 0 and
      doc.bookViews[0].activeTab < doc.sheets.len:
    hasActive = true
    activeName = doc.sheets[doc.bookViews[0].activeTab].name
  let moving = doc.sheets[idx]
  var rest: seq[XlsxWSheet] = @[]
  for i, s in doc.sheets:
    if i != idx: rest.add s
  var reordered: seq[XlsxWSheet] = @[]
  for i, s in rest:
    if i == newIndex: reordered.add moving
    reordered.add s
  if newIndex == rest.len:
    reordered.add moving
  doc.sheets = reordered
  doc.rebuildSheetIdx()
  if hasActive:
    doc.bookViews[0].activeTab = doc.sheetIdx[activeName.toLowerAscii()]
    for i, s in doc.sheets.mpairs:
      if s.views.len > 0:
        s.views[0].tabSelected = i == doc.bookViews[0].activeTab

# ------------------------------------------------------- W4g: insert/delete

proc shiftAxisBounds(start, last, atPos, count: int, deleting: bool): tuple[
    keep: bool, first, last: int] =
  ## Shift one axis interval [start, last] for insert/delete at `atPos`.
  ## Insert: at/inside the interval expands or moves it down. Delete:
  ## overlap shrinks it; fully inside the deleted band drops it.
  if not deleting:
    if start >= atPos: return (true, start + count, last + count)
    if last >= atPos: return (true, start, last + count)
    return (true, start, last)
  let bandEnd = atPos + count - 1
  if last < atPos: return (true, start, last)
  if start > bandEnd: return (true, start - count, last - count)
  let overlap = min(last, bandEnd) - max(start, atPos) + 1
  let nf = if start < atPos: start else: atPos
  let nl = last - overlap
  (nl >= nf, nf, nl)

proc canonRefStr(fc, fr, lc, lr: int): string =
  let a = joinCellName(fc, fr)
  if fc == lc and fr == lr: a else: a & ":" & joinCellName(lc, lr)

proc adjustAxisPos(pos, atPos, count: int, deleting: bool,
    partIdx: int): tuple[ok: bool, val: int] =
  ## One endpoint position under insert/delete. Delete clamps range
  ## endpoints (start -> band start, end -> band start - 1); single
  ## cells inside the band report not-ok (callers emit #REF!/drop).
  if not deleting:
    return (true, if pos >= atPos: pos + count else: pos)
  let bandEnd = atPos + count - 1
  if pos < atPos: return (true, pos)
  if pos > bandEnd: return (true, pos - count)
  if partIdx == 0: return (true, atPos)
  if partIdx == 1: return (true, atPos - 1)
  (false, pos)

proc shiftRefPart(part: string, axisRow: bool, atPos, count: int,
    deleting: bool, partIdx: int): tuple[ok: bool, text: string,
    col, row: int] =
  ## Shift one `A1`-style part (cell, whole-col, or whole-row) along
  ## one axis. Unparseable parts pass through unchanged. `col`/`row`
  ## are -1 when the part has no such component.
  result = (true, part, -1, -1)
  var i = 0
  var absCol = false
  if i < part.len and part[i] == '$':
    absCol = true
    inc i
  let colStart = i
  while i < part.len and part[i] in {'A' .. 'Z', 'a' .. 'z'}:
    inc i
  let letters = part[colStart ..< i]
  var absRow = false
  if i < part.len and part[i] == '$':
    absRow = true
    inc i
  let rowStart = i
  while i < part.len and part[i] in {'0' .. '9'}:
    inc i
  if i != part.len: return
  let digits = part[rowStart ..< i]
  if letters == "" and digits == "":
    return
  if letters != "" and digits == "":
    # Whole-column part: only column ops apply.
    if axisRow: return
    var cn = 0
    try: cn = columnNameToNumber(letters)
    except XlsxError: return
    if cn < 1 or cn > XlsxMaxCols: return
    let (ok, val) = adjustAxisPos(cn, atPos, count, deleting, partIdx)
    if not ok or val < 1 or val > XlsxMaxCols:
      return (false, "", cn, -1)
    result.text = (if absCol: "$" else: "") & columnNumberToName(val)
    result.col = val
    return
  if letters == "" and digits != "":
    # Whole-row part: only row ops apply.
    if not axisRow: return
    var rn = 0
    try: rn = parseInt(digits)
    except ValueError: return
    if rn < 1 or rn > XlsxMaxRows: return
    let (ok, val) = adjustAxisPos(rn, atPos, count, deleting, partIdx)
    if not ok or val < 1 or val > XlsxMaxRows:
      return (false, "", -1, rn)
    result.text = (if absRow: "$" else: "") & $val
    result.row = val
    return
  var cn = 0
  var rn = 0
  try:
    cn = columnNameToNumber(letters)
    rn = parseInt(digits)
  except XlsxError:
    return
  except ValueError:
    return
  if cn < 1 or cn > XlsxMaxCols or rn < 1 or rn > XlsxMaxRows:
    return
  var newCol = cn
  var newRow = rn
  if axisRow:
    let (ok, val) = adjustAxisPos(rn, atPos, count, deleting, partIdx)
    if not ok or val < 1 or val > XlsxMaxRows:
      return (false, "", cn, rn)
    newRow = val
  else:
    let (ok, val) = adjustAxisPos(cn, atPos, count, deleting, partIdx)
    if not ok or val < 1 or val > XlsxMaxCols:
      return (false, "", cn, rn)
    newCol = val
  result.text = (if absCol: "$" else: "") & columnNumberToName(newCol) &
    (if absRow: "$" else: "") & $newRow
  result.col = newCol
  result.row = newRow

proc shiftRefTokenText(token, targetSheet, ownSheet: string,
    axisRow: bool, atPos, count: int, deleting: bool): string =
  ## Shift one formula range token if it addresses `targetSheet`
  ## (qualified) or the cell's own sheet (unqualified). Returns the
  ## token unchanged for other sheets / unparseable shapes, and
  ## `#REF!` when the referenced cell/range is deleted or overflows.
  let bang = token.rfind('!')
  var applies = false
  var prefix = ""
  var refPart = token
  if bang >= 0:
    let specRaw = token[0 ..< bang]
    refPart = token[bang + 1 .. ^1]
    prefix = specRaw & "!"
    var spec = specRaw
    if spec.startsWith("'") and spec.endsWith("'") and spec.len >= 2:
      spec = spec[1 ..< spec.len - 1].replace("''", "'")
    for nm in spec.split(':'):
      if nm.cmpIgnoreCase(targetSheet) == 0:
        applies = true
        break
  else:
    applies = ownSheet != "" and
      ownSheet.cmpIgnoreCase(targetSheet) == 0
  if not applies: return token
  let parts = refPart.split(':')
  if parts.len > 2: return token
  var texts: seq[string] = @[]
  var axisVals: seq[int] = @[]
  for pi, part in parts:
    let partIdx = if parts.len > 1: pi else: -1
    let (ok, text, col, row) = shiftRefPart(part, axisRow, atPos,
      count, deleting, partIdx)
    if not ok: return "#REF!"
    texts.add text
    axisVals.add(if axisRow: row else: col)
  if parts.len == 2 and axisVals[0] >= 0 and axisVals[1] >= 0 and
      axisVals[0] > axisVals[1]:
    return "#REF!"
  prefix & texts.join(":")

proc shiftFormulaRefs(text, targetSheet, ownSheet: string, axisRow: bool,
    atPos, count: int, deleting: bool): string =
  ## Rewrite cell references in a formula for a structural edit.
  ## Re-renders through the efp tokenizer (quote normalization of the
  ## shared-formula path applies).
  if text == "": return ""
  var toks = parseFormulaToks(text)
  for t in toks.mitems:
    if t.kind == ftkOperand and t.sub == ftsRange:
      let nt = shiftRefTokenText(t.text, targetSheet, ownSheet, axisRow,
        atPos, count, deleting)
      if nt == "#REF!":
        t.sub = ftsError
        t.text = "#REF!"
      else:
        t.text = nt
  renderFormulaToks(toks)

proc shiftSqrefList(sqref, axisRowStr, targetSheet: string,
    axisRow: bool, atPos, count: int, deleting: bool): string =
  ## Shift a space-separated sqref list; tokens fully in a deleted
  ## band drop out. Unparseable tokens (whole-col/row refs, names)
  ## pass through verbatim. `axisRowStr` unused (kept for symmetry).
  discard axisRowStr
  discard targetSheet
  var kept: seq[string] = @[]
  for tok in sqref.split(' '):
    if tok == "": continue
    try:
      let (fc, fr, lc, lr) = parseMergeBounds(tok, "sqref")
      var nfc, nfr, nlc, nlr: int
      var keep: bool
      if axisRow:
        let (k1, a1, a2) = shiftAxisBounds(fr, lr, atPos, count, deleting)
        keep = k1
        nfr = a1
        nlr = a2
        nfc = fc
        nlc = lc
      else:
        let (k1, a1, a2) = shiftAxisBounds(fc, lc, atPos, count, deleting)
        keep = k1
        nfc = a1
        nlc = a2
        nfr = fr
        nlr = lr
      if keep:
        kept.add canonRefStr(nfc, nfr, nlc, nlr)
    except XlsxError:
      kept.add tok
  kept.join(" ")

proc shiftLocationStr(loc, targetSheet: string, axisRow: bool,
    atPos, count: int, deleting: bool): string =
  ## Shift the ref part of an internal hyperlink location pointing at
  ## `targetSheet`; other locations pass through. Deleted targets
  ## become `#REF!`.
  var bang = -1
  if loc.startsWith("'"):
    let close = loc.find("'!", 1)
    if close >= 0: bang = close + 1
  if bang < 0:
    bang = loc.rfind('!')
  if bang < 0: return loc
  var spec = loc[0 ..< bang]
  if spec.startsWith("'") and spec.endsWith("'") and spec.len >= 2:
    spec = spec[1 ..< spec.len - 1].replace("''", "'")
  if spec.cmpIgnoreCase(targetSheet) != 0: return loc
  let (ok, text, _, _) = shiftRefPart(loc[bang + 1 .. ^1], axisRow,
    atPos, count, deleting, -1)
  if not ok: return "#REF!"
  loc[0 .. bang] & text

proc shiftIntTable[T](t: Table[int, T], atPos, count: int,
    deleting: bool): Table[int, T] =
  ## Shift/drop row-keyed table entries for one structural edit.
  result = initTable[int, T]()
  let bandEnd = atPos + count - 1
  for k, v in t.pairs:
    if deleting:
      if k >= atPos and k <= bandEnd: continue
      result[if k > bandEnd: k - count else: k] = v
    else:
      result[if k >= atPos: k + count else: k] = v

proc shiftBreakList(brks: seq[XlsxBrk], atPos, count: int,
    deleting: bool): seq[XlsxBrk] =
  ## Shift/drop breaks by their after-row/col id.
  let bandEnd = atPos + count - 1
  for b in brks:
    var nb = b
    if deleting:
      if b.id >= atPos and b.id <= bandEnd: continue
      if b.id > bandEnd: nb.id = b.id - count
    elif b.id >= atPos:
      nb.id = b.id + count
    result.add nb

proc shiftSingleRefStr(refStr: string, axisRow: bool, atPos, count: int,
    deleting: bool): string =
  ## Shift a single-cell ref for views (freeze topLeftCell); deleted
  ## positions clamp to the first surviving row/col. Unparseable
  ## refs pass through.
  try:
    let (fc, fr, lc, lr) = parseMergeBounds(refStr, "ref")
    discard (lc, lr)
    var (col, row) = (fc, fr)
    let pos = if axisRow: row else: col
    let bandEnd = atPos + count - 1
    var newPos = pos
    if deleting:
      if pos > bandEnd: newPos = pos - count
      elif pos >= atPos: newPos = atPos
    elif pos >= atPos:
      newPos = pos + count
    if axisRow: row = newPos else: col = newPos
    joinCellName(col, row)
  except XlsxError:
    refStr

proc doShift(doc: var XlsxDoc, sheet: string, axisRow: bool,
    atPos, count: int, deleting: bool) =
  ## Shared insert/delete engine (see public procs). Shifts target
  ## sheet structures, rewrites formulas workbook-wide (qualified
  ## refs to the target sheet plus unqualified refs on the target
  ## sheet), defined names, and internal hyperlink locations.
  ## Carried parts' internal refs (pivot caches, carried tables) and
  ## conditional-format rule formulas are not rewritten.
  let idx = doc.sheetIndex(sheet)
  if doc.sheets[idx].isChartSheet:
    raise newException(XlsxError,
      "cannot insert/delete rows or columns on a chartsheet")
  if count < 1:
    raise newException(XlsxError, "count must be positive: " & $count)
  let maxPos = if axisRow: XlsxMaxRows else: XlsxMaxCols
  if atPos < 1 or atPos > maxPos:
    raise newException(XlsxError, "position out of range: " & $atPos)
  if atPos + count - 1 > maxPos:
    raise newException(XlsxError, "range exceeds sheet limits")
  let targetName = doc.sheets[idx].name
  doc.calcChainDrop = true # structural edits invalidate chain refs
  let bandEnd = atPos + count - 1
  if not deleting:
    var maxExisting = 0
    for key in doc.sheets[idx].cells.keys:
      let (c, r) = keyColRow(key)
      maxExisting = max(maxExisting, if axisRow: r else: c)
    for m in doc.sheets[idx].merges:
      maxExisting = max(maxExisting, if axisRow: m.lastRow else: m.lastCol)
    if maxExisting + count > maxPos:
      raise newException(XlsxError,
        "insert would push cells beyond sheet limits")
  if deleting:
    for key, cell in doc.sheets[idx].cells.pairs:
      let (c, r) = keyColRow(key)
      let pos = if axisRow: r else: c
      if pos >= atPos and pos <= bandEnd and
          cell.kind == wckString and doc.sstTotal > 0:
        dec doc.sstTotal
  # Cells (with formula rewriting on the target sheet).
  var newCells = initTable[int, XlsxWCell]()
  for key, cell in doc.sheets[idx].cells.pairs:
    var (col, row) = keyColRow(key)
    let pos = if axisRow: row else: col
    if deleting and pos >= atPos and pos <= bandEnd:
      continue
    var newPos = pos
    if deleting:
      if pos > bandEnd: newPos = pos - count
    elif pos >= atPos:
      newPos = pos + count
    if axisRow: row = newPos else: col = newPos
    var cell2 = cell
    if cell.kind == wckFormula and cell.formula != "":
      cell2.formula = shiftFormulaRefs(cell.formula, targetName,
        targetName, axisRow, atPos, count, deleting)
    if cell.kind == wckFormula and cell.ftype != "" and cell.`ref` != "":
      try:
        let (fc, fr, lc, lr) = parseMergeBounds(cell.`ref`, "arrayRef")
        var (nfc, nfr, nlc, nlr) = (fc, fr, lc, lr)
        var keep: bool
        if axisRow:
          let (k, a1, a2) = shiftAxisBounds(fr, lr, atPos, count, deleting)
          keep = k
          nfr = a1
          nlr = a2
        else:
          let (k, a1, a2) = shiftAxisBounds(fc, lc, atPos, count, deleting)
          keep = k
          nfc = a1
          nlc = a2
        if keep:
          cell2.`ref` = canonRefStr(nfc, nfr, nlc, nlr)
        else:
          cell2.ftype = ""
          cell2.`ref` = ""
      except XlsxError:
        discard
    newCells[cellKey(col, row)] = cell2
  doc.sheets[idx].cells = newCells
  # Merges.
  var newMerges: seq[XlsxMerge] = @[]
  for m in doc.sheets[idx].merges:
    var (fc, fr, lc, lr) = (m.firstCol, m.firstRow, m.lastCol, m.lastRow)
    var keep: bool
    if axisRow:
      let (k, a1, a2) = shiftAxisBounds(fr, lr, atPos, count, deleting)
      keep = k
      fr = a1
      lr = a2
    else:
      let (k, a1, a2) = shiftAxisBounds(fc, lc, atPos, count, deleting)
      keep = k
      fc = a1
      lc = a2
    if keep:
      var nm = m
      nm.firstCol = fc
      nm.firstRow = fr
      nm.lastCol = lc
      nm.lastRow = lr
      nm.`ref` = canonRefStr(fc, fr, lc, lr)
      newMerges.add nm
  doc.sheets[idx].merges = newMerges
  # Row keyed tables / column ranges.
  if axisRow:
    doc.sheets[idx].rowHeights = shiftIntTable(
      doc.sheets[idx].rowHeights, atPos, count, deleting)
    doc.sheets[idx].rowHidden = shiftIntTable(
      doc.sheets[idx].rowHidden, atPos, count, deleting)
    doc.sheets[idx].rowStyleIdxs = shiftIntTable(
      doc.sheets[idx].rowStyleIdxs, atPos, count, deleting)
    doc.sheets[idx].rowCustomFormat = shiftIntTable(
      doc.sheets[idx].rowCustomFormat, atPos, count, deleting)
    doc.sheets[idx].rowProps = shiftIntTable(
      doc.sheets[idx].rowProps, atPos, count, deleting)
    doc.sheets[idx].rowBreaks.brks = shiftBreakList(
      doc.sheets[idx].rowBreaks.brks, atPos, count, deleting)
  else:
    var newCols: seq[XlsxCol] = @[]
    for c in doc.sheets[idx].cols:
      let (keep, a1, a2) = shiftAxisBounds(c.min, c.max, atPos, count,
        deleting)
      if keep:
        var nc = c
        nc.min = a1
        nc.max = a2
        newCols.add nc
    doc.sheets[idx].cols = newCols
    doc.sheets[idx].colBreaks.brks = shiftBreakList(
      doc.sheets[idx].colBreaks.brks, atPos, count, deleting)
  # Hyperlink refs on the target sheet.
  var newLinks: seq[XlsxHyperlink] = @[]
  for h in doc.sheets[idx].hyperlinks:
    let shifted = shiftSqrefList(h.cell, "", targetName, axisRow, atPos,
      count, deleting)
    if shifted != "":
      var nh = h
      nh.cell = shifted
      newLinks.add nh
  doc.sheets[idx].hyperlinks = newLinks
  # CF/DV sqrefs on the target sheet.
  var newCF: seq[XlsxConditionalFormatting] = @[]
  for b in doc.sheets[idx].conditionalFormats:
    let shifted = shiftSqrefList(b.sqref, "", targetName, axisRow, atPos,
      count, deleting)
    if shifted != "":
      var nb = b
      nb.sqref = shifted
      newCF.add nb
  doc.sheets[idx].conditionalFormats = newCF
  var newDVs: seq[XlsxDataValidation] = @[]
  for dv in doc.sheets[idx].dataValidations:
    let shifted = shiftSqrefList(dv.sqref, "", targetName, axisRow, atPos,
      count, deleting)
    if shifted != "":
      var nd = dv
      nd.sqref = shifted
      newDVs.add nd
  doc.sheets[idx].dataValidations = newDVs
  # Authored tables.
  var newTables: seq[XlsxTable] = @[]
  for t in doc.sheets[idx].tables:
    let (fc, fr, lc, lr) = parseMergeBounds(t.`ref`, "table")
    var (nfc, nfr, nlc, nlr) = (fc, fr, lc, lr)
    var keep: bool
    if axisRow:
      let (k, a1, a2) = shiftAxisBounds(fr, lr, atPos, count, deleting)
      keep = k
      nfr = a1
      nlr = a2
    else:
      let (k, a1, a2) = shiftAxisBounds(fc, lc, atPos, count, deleting)
      keep = k
      nfc = a1
      nlc = a2
    if keep:
      var nt = t
      nt.`ref` = canonRefStr(nfc, nfr, nlc, nlr)
      newTables.add nt
  doc.sheets[idx].tables = newTables
  # Pictures and comments anchors.
  var newPics: seq[XlsxPicture] = @[]
  for p in doc.sheets[idx].pictures:
    let (c, r) = splitCellRef(p.cell)
    let pos = if axisRow: r else: c
    if deleting and pos >= atPos and pos <= bandEnd: continue
    var np = p
    var (nc, nr) = (c, r)
    if axisRow:
      nr = if deleting: (if pos > bandEnd: pos - count else: pos)
        else: (if pos >= atPos: pos + count else: pos)
    else:
      nc = if deleting: (if pos > bandEnd: pos - count else: pos)
        else: (if pos >= atPos: pos + count else: pos)
    np.cell = joinCellName(nc, nr)
    newPics.add np
  doc.sheets[idx].pictures = newPics
  var newCmts: seq[XlsxComment] = @[]
  for cm in doc.sheets[idx].comments:
    let (c, r) = splitCellRef(cm.cell)
    let pos = if axisRow: r else: c
    if deleting and pos >= atPos and pos <= bandEnd: continue
    var ncm = cm
    var (nc, nr) = (c, r)
    if axisRow:
      nr = if deleting: (if pos > bandEnd: pos - count else: pos)
        else: (if pos >= atPos: pos + count else: pos)
    else:
      nc = if deleting: (if pos > bandEnd: pos - count else: pos)
        else: (if pos >= atPos: pos + count else: pos)
    ncm.cell = joinCellName(nc, nr)
    newCmts.add ncm
  doc.sheets[idx].comments = newCmts
  # Freeze panes on the target sheet.
  for v in doc.sheets[idx].views.mitems:
    if not v.hasPane: continue
    if axisRow:
      let old = int(v.pane.ySplit)
      if deleting:
        if old >= atPos:
          let overlap = max(0, min(old, bandEnd) - atPos + 1)
          v.pane.ySplit = float(old - overlap)
      elif atPos <= old:
        v.pane.ySplit = float(old + count)
    else:
      let old = int(v.pane.xSplit)
      if deleting:
        if old >= atPos:
          let overlap = max(0, min(old, bandEnd) - atPos + 1)
          v.pane.xSplit = float(old - overlap)
      elif atPos <= old:
        v.pane.xSplit = float(old + count)
    if v.pane.topLeftCell != "":
      v.pane.topLeftCell = shiftSingleRefStr(v.pane.topLeftCell, axisRow,
        atPos, count, deleting)
  # Workbook-wide: other sheets' formulas, defined names, locations.
  for si2, other in doc.sheets.mpairs:
    if si2 == idx: continue
    for key, cell in other.cells.mpairs:
      discard key
      if cell.kind == wckFormula and cell.formula != "":
        cell.formula = shiftFormulaRefs(cell.formula, targetName,
          other.name, axisRow, atPos, count, deleting)
  for dn in doc.definedNames.mitems:
    let own = if dn.scope == "Workbook": "" else: dn.scope
    dn.refersTo = shiftFormulaRefs(dn.refersTo, targetName, own, axisRow,
      atPos, count, deleting)
  for s in doc.sheets.mitems:
    for h in s.hyperlinks.mitems:
      if h.location != "":
        h.location = shiftLocationStr(h.location, targetName, axisRow,
          atPos, count, deleting)

proc insertRows*(doc: var XlsxDoc, sheet: string, atRow: int,
    count = 1) =
  ## Insert rows at a 1-based position, shifting cells, merges,
  ## geometry, CF/DV ranges, tables, pictures, comments, freeze
  ## panes, and rewriting formulas workbook-wide (qualified refs to
  ## this sheet plus unqualified refs on it). Carried parts'
  ## internal refs are not rewritten.
  doc.doShift(sheet, true, atRow, count, false)

proc deleteRows*(doc: var XlsxDoc, sheet: string, atRow: int,
    count = 1) =
  ## Delete rows at a 1-based position (see `insertRows` for what
  ## shifts). References into the deleted band become `#REF!`.
  doc.doShift(sheet, true, atRow, count, true)

proc insertCols*(doc: var XlsxDoc, sheet: string, atCol: int,
    count = 1) =
  ## Insert columns at a 1-based position (see `insertRows`).
  doc.doShift(sheet, false, atCol, count, false)

proc deleteCols*(doc: var XlsxDoc, sheet: string, atCol: int,
    count = 1) =
  ## Delete columns at a 1-based position (see `insertRows`).
  doc.doShift(sheet, false, atCol, count, true)

# ------------------------------------------------------------- serialization

proc sheetBounds(s: XlsxWSheet): tuple[found: bool, minCol, minRow,
    maxCol, maxRow: int] =
  var first = true
  for key in s.cells.keys:
    let (col, row) = keyColRow(key)
    if first:
      result = (true, col, row, col, row)
      first = false
    else:
      result.minCol = min(result.minCol, col)
      result.minRow = min(result.minRow, row)
      result.maxCol = max(result.maxCol, col)
      result.maxRow = max(result.maxRow, row)
  for m in s.merges: # a merge range counts as used even when empty
    for (col, row) in [(m.firstCol, m.firstRow), (m.lastCol, m.lastRow)]:
      if first:
        result = (true, col, row, col, row)
        first = false
      else:
        result.minCol = min(result.minCol, col)
        result.minRow = min(result.minRow, row)
        result.maxCol = max(result.maxCol, col)
        result.maxRow = max(result.maxRow, row)

proc writeCell(e: var XlsxEmit, doc: var XlsxDoc, col, row: int,
    cell: XlsxWCell) =
  let r = joinCellName(col, row)
  var base = xlsxAttr("r", r)
  if cell.styleIdx > 0: base.add xlsxAttr("s", $cell.styleIdx)
  case cell.kind
  of wckString:
    let idx = if cell.runs.len > 0 and not isPlainRuns(cell.runs):
      doc.internRich(cell.runs)
    else:
      doc.internString(cell.strVal)
    e.openTag("c", base & xlsxAttr("t", "s"))
    e.elemNode("v", $idx)
    e.closeTag("c")
  of wckNumber:
    e.openTag("c", base)
    e.elemNode("v", cell.numRaw)
    e.closeTag("c")
  of wckBool:
    e.openTag("c", base & xlsxAttr("t", "b"))
    e.elemNode("v", if cell.boolVal: "1" else: "0")
    e.closeTag("c")
  of wckDate:
    e.openTag("c", base)
    e.elemNode("v", excelFloatStr(cell.dateSerial))
    e.closeTag("c")
  of wckFormula:
    let ctype = if cell.cachedKind != "": cell.cachedKind
      elif cell.cachedIsStr: "str" else: ""
    if ctype != "":
      e.openTag("c", base & xlsxAttr("t", ctype))
    else:
      e.openTag("c", base)
    var fattrs = ""
    if cell.ftype != "": fattrs.add xlsxAttr("t", cell.ftype)
    if cell.`ref` != "": fattrs.add xlsxAttr("ref", cell.`ref`)
    if cell.dt2d: fattrs.add xlsxAttr("dt2D", "1")
    if cell.dtr: fattrs.add xlsxAttr("dtr", "1")
    if cell.r1 != "": fattrs.add xlsxAttr("r1", cell.r1)
    if cell.r2 != "": fattrs.add xlsxAttr("r2", cell.r2)
    e.elemNode("f", cell.formula, fattrs)
    if cell.cachedVal != "" or ctype != "":
      e.elemNode("v", cell.cachedVal)
    e.closeTag("c")
  of wckError:
    e.openTag("c", base & xlsxAttr("t", "e"))
    e.elemNode("v", cell.errText)
    e.closeTag("c")

proc writeColorElem(e: var XlsxEmit, tag: string, spec: XlsxColorSpec,
    fallback: Color): bool ## forward (defined with the style writers)

proc writeCfvo(e: var XlsxEmit, v: XlsxCfvo) =
  var attrs = xlsxAttr("type", v.voType)
  if v.val != "": attrs.add xlsxAttr("val", v.val)
  e.emptyTag("cfvo", attrs)

proc writeCfRule(e: var XlsxEmit, rule: XlsxCfRule) =
  ## One `cfRule` element (reader `parseCfRule` inverse).
  var attrs = xlsxAttr("type", rule.cfType) &
    xlsxAttr("priority", $rule.priority)
  if rule.dxfId >= 0: attrs.add xlsxAttr("dxfId", $rule.dxfId)
  if rule.stopIfTrue: attrs.add xlsxAttr("stopIfTrue", "1")
  if rule.operator != "": attrs.add xlsxAttr("operator", rule.operator)
  if rule.text != "": attrs.add xlsxAttr("text", rule.text)
  if rule.timePeriod != "":
    attrs.add xlsxAttr("timePeriod", rule.timePeriod)
  if rule.hasRank: attrs.add xlsxAttr("rank", $rule.rank)
  if rule.percent and rule.cfType != "iconSet":
    attrs.add xlsxAttr("percent", "1")
  if rule.bottom: attrs.add xlsxAttr("bottom", "1")
  if rule.aboveAverage: attrs.add xlsxAttr("aboveAverage", "1")
  if rule.equalAverage: attrs.add xlsxAttr("equalAverage", "1")
  let hasChild = rule.formulas.len > 0 or
    rule.cfType in ["colorScale", "dataBar", "iconSet"]
  if not hasChild:
    e.emptyTag("cfRule", attrs)
    return
  e.openTag("cfRule", attrs)
  for f in rule.formulas:
    e.elemNode("formula", f)
  case rule.cfType
  of "colorScale":
    e.openTag("colorScale")
    for v in rule.cfvos: e.writeCfvo(v)
    for spec in rule.colors:
      if not e.writeColorElem("color", spec, Color(valid: false)):
        e.emptyTag("color")
    e.closeTag("colorScale")
  of "dataBar":
    var dattrs = ""
    if rule.dataBarMinLength != 0:
      dattrs.add xlsxAttr("minLength", $rule.dataBarMinLength)
    if rule.dataBarMaxLength != 0:
      dattrs.add xlsxAttr("maxLength", $rule.dataBarMaxLength)
    if rule.hasShowValue:
      dattrs.add xlsxAttr("showValue", if rule.showValue: "1" else: "0")
    e.openTag("dataBar", dattrs)
    for v in rule.cfvos: e.writeCfvo(v)
    if rule.hasColor:
      discard e.writeColorElem("color", rule.color, Color(valid: false))
    if rule.hasNegativeColor:
      discard e.writeColorElem("negativeColor", rule.negativeColor,
        Color(valid: false))
    e.closeTag("dataBar")
  of "iconSet":
    var iattrs = ""
    if rule.iconSet != "": iattrs.add xlsxAttr("iconSet", rule.iconSet)
    if rule.hasShowValue:
      iattrs.add xlsxAttr("showValue", if rule.showValue: "1" else: "0")
    if rule.reverseIcons: iattrs.add xlsxAttr("reverse", "1")
    if rule.percent: iattrs.add xlsxAttr("percent", "1")
    e.openTag("iconSet", iattrs)
    for v in rule.cfvos: e.writeCfvo(v)
    e.closeTag("iconSet")
  else:
    discard
  e.closeTag("cfRule")

proc writePreserved(e: var XlsxEmit, s: XlsxWSheet, slot: string) =
  ## Re-emit carried inner-XML elements for one schema slot verbatim.
  for p in s.preserved:
    if p.tag == slot:
      e.addRaw(p.xml)

proc writeFilterColumn(e: var XlsxEmit, c: XlsxFilterColumn) =
  ## One `filterColumn` in excelize child order: customFilters,
  ## filters, colorFilter, dynamicFilter, iconFilter, top10.
  var attrs = xlsxAttr("colId", $c.colId)
  if c.hiddenButton: attrs.add xlsxAttr("hiddenButton", "1")
  if c.showButton: attrs.add xlsxAttr("showButton", "1")
  let hasChild = c.hasCustomFilters or c.hasFilters or c.hasColorFilter or
    c.hasDynamicFilter or c.hasIconFilter or c.hasTop10
  if not hasChild:
    e.emptyTag("filterColumn", attrs)
    return
  e.openTag("filterColumn", attrs)
  if c.hasCustomFilters:
    var cattrs = ""
    if c.customFilters.andJoin: cattrs.add xlsxAttr("and", "1")
    if c.customFilters.filters.len == 0:
      e.emptyTag("customFilters", cattrs)
    else:
      e.openTag("customFilters", cattrs)
      for f in c.customFilters.filters:
        var fattrs = ""
        if f.operator != "": fattrs.add xlsxAttr("operator", f.operator)
        if f.val != "": fattrs.add xlsxAttr("val", f.val)
        e.emptyTag("customFilter", fattrs)
      e.closeTag("customFilters")
  if c.hasFilters:
    var fattrs = ""
    if c.filters.blank: fattrs.add xlsxAttr("blank", "1")
    if c.filters.calendarType != "":
      fattrs.add xlsxAttr("calendarType", c.filters.calendarType)
    if c.filters.filters.len == 0 and c.filters.dateGroupItems.len == 0:
      e.emptyTag("filters", fattrs)
    else:
      e.openTag("filters", fattrs)
      for f in c.filters.filters:
        e.emptyTag("filter", xlsxAttr("val", f.val))
      for d in c.filters.dateGroupItems:
        var dattrs = ""
        if d.dateTimeGrouping != "":
          dattrs.add xlsxAttr("dateTimeGrouping", d.dateTimeGrouping)
        if d.day != 0: dattrs.add xlsxAttr("day", $d.day)
        if d.hour != 0: dattrs.add xlsxAttr("hour", $d.hour)
        if d.minute != 0: dattrs.add xlsxAttr("minute", $d.minute)
        if d.month != 0: dattrs.add xlsxAttr("month", $d.month)
        if d.second != 0: dattrs.add xlsxAttr("second", $d.second)
        if d.year != 0: dattrs.add xlsxAttr("year", $d.year)
        e.emptyTag("dateGroupItem", dattrs)
      e.closeTag("filters")
  if c.hasColorFilter:
    e.emptyTag("colorFilter",
      xlsxAttr("cellColor", if c.colorFilter.cellColor: "1" else: "0") &
      xlsxAttr("dxfId", $c.colorFilter.dxfId))
  if c.hasDynamicFilter:
    var dattrs = ""
    if c.dynamicFilter.filterType != "":
      dattrs.add xlsxAttr("type", c.dynamicFilter.filterType)
    if c.dynamicFilter.val != 0.0:
      dattrs.add xlsxAttr("val", $c.dynamicFilter.val)
    if c.dynamicFilter.valIso != "":
      dattrs.add xlsxAttr("valIso", c.dynamicFilter.valIso)
    if c.dynamicFilter.maxValIso != "":
      dattrs.add xlsxAttr("maxValIso", c.dynamicFilter.maxValIso)
    e.emptyTag("dynamicFilter", dattrs)
  if c.hasIconFilter:
    var iattrs = xlsxAttr("iconId", $c.iconFilter.iconId)
    if c.iconFilter.iconSet != "":
      iattrs.add xlsxAttr("iconSet", c.iconFilter.iconSet)
    e.emptyTag("iconFilter", iattrs)
  if c.hasTop10:
    var tattrs = ""
    if c.top10.filterVal != 0.0:
      tattrs.add xlsxAttr("filterVal", $c.top10.filterVal)
    if c.top10.percent: tattrs.add xlsxAttr("percent", "1")
    tattrs.add xlsxAttr("top", if c.top10.top: "1" else: "0")
    if c.top10.val != 0.0: tattrs.add xlsxAttr("val", $c.top10.val)
    e.emptyTag("top10", tattrs)
  e.closeTag("filterColumn")

proc writeAutoFilter(e: var XlsxEmit, af: XlsxAutoFilter) =
  ## `<autoFilter>` element (reader inverse in `sheet.nim`).
  if af.columns.len == 0:
    e.emptyTag("autoFilter", xlsxAttr("ref", af.`ref`))
    return
  e.openTag("autoFilter", xlsxAttr("ref", af.`ref`))
  for c in af.columns:
    e.writeFilterColumn(c)
  e.closeTag("autoFilter")

proc writeBreaks(e: var XlsxEmit, tag: string, breaks: XlsxBreaks) =
  ## `<rowBreaks>`/`<colBreaks>` with computed count; a stored
  ## manualBreakCount of 0 recomputes from `man` flags.
  var manual = breaks.manualBreakCount
  if manual == 0:
    for b in breaks.brks:
      if b.man: inc manual
  var attrs = xlsxAttr("count", $breaks.brks.len)
  if manual != 0: attrs.add xlsxAttr("manualBreakCount", $manual)
  e.openTag(tag, attrs)
  for b in breaks.brks:
    var battrs = xlsxAttr("id", $b.id) & xlsxAttr("min", $b.min) &
      xlsxAttr("max", $b.max)
    if b.man: battrs.add xlsxAttr("man", "1")
    if b.pt: battrs.add xlsxAttr("pt", "1")
    e.emptyTag("brk", battrs)
  e.closeTag(tag)

proc writeSheetView(e: var XlsxEmit, v: XlsxSheetView) =
  ## One `sheetViews/sheetView` element (reader inverse in `sheet.nim`).
  var attrs = ""
  if v.windowProtection: attrs.add xlsxAttr("windowProtection", "1")
  if v.showFormulas: attrs.add xlsxAttr("showFormulas", "1")
  if v.hasShowGridLines:
    attrs.add xlsxAttr("showGridLines", if v.showGridLines: "1" else: "0")
  if v.hasShowRowColHeaders:
    attrs.add xlsxAttr("showRowColHeaders",
      if v.showRowColHeaders: "1" else: "0")
  if v.hasShowZeros:
    attrs.add xlsxAttr("showZeros", if v.showZeros: "1" else: "0")
  if v.rightToLeft: attrs.add xlsxAttr("rightToLeft", "1")
  if v.tabSelected: attrs.add xlsxAttr("tabSelected", "1")
  if v.hasShowRuler:
    attrs.add xlsxAttr("showRuler", if v.showRuler: "1" else: "0")
  if v.hasShowWhiteSpace:
    attrs.add xlsxAttr("showWhiteSpace",
      if v.showWhiteSpace: "1" else: "0")
  if v.showOutlineSymbols: attrs.add xlsxAttr("showOutlineSymbols", "1")
  if v.hasDefaultGridColor:
    attrs.add xlsxAttr("defaultGridColor",
      if v.defaultGridColor: "1" else: "0")
  if v.view != "": attrs.add xlsxAttr("view", v.view)
  if v.topLeftCell != "": attrs.add xlsxAttr("topLeftCell", v.topLeftCell)
  if v.colorId != 0: attrs.add xlsxAttr("colorId", $v.colorId)
  if v.zoomScale != 0.0: attrs.add xlsxAttr("zoomScale", $v.zoomScale)
  if v.zoomScaleNormal != 0.0:
    attrs.add xlsxAttr("zoomScaleNormal", $v.zoomScaleNormal)
  if v.zoomScalePageLayoutView != 0.0:
    attrs.add xlsxAttr("zoomScalePageLayoutView",
      $v.zoomScalePageLayoutView)
  if v.zoomScaleSheetLayoutView != 0.0:
    attrs.add xlsxAttr("zoomScaleSheetLayoutView",
      $v.zoomScaleSheetLayoutView)
  attrs.add xlsxAttr("workbookViewId", $v.workbookViewId)
  if not v.hasPane and v.selections.len == 0:
    e.emptyTag("sheetView", attrs)
    return
  e.openTag("sheetView", attrs)
  if v.hasPane:
    var pattrs = ""
    if v.pane.xSplit != 0.0: pattrs.add xlsxAttr("xSplit", $v.pane.xSplit)
    if v.pane.ySplit != 0.0: pattrs.add xlsxAttr("ySplit", $v.pane.ySplit)
    if v.pane.topLeftCell != "":
      pattrs.add xlsxAttr("topLeftCell", v.pane.topLeftCell)
    if v.pane.activePane != "":
      pattrs.add xlsxAttr("activePane", v.pane.activePane)
    if v.pane.state != "": pattrs.add xlsxAttr("state", v.pane.state)
    e.emptyTag("pane", pattrs)
  for sel in v.selections:
    var sattrs = ""
    if sel.pane != "": sattrs.add xlsxAttr("pane", sel.pane)
    if sel.activeCell != "": sattrs.add xlsxAttr("activeCell", sel.activeCell)
    if sel.hasActiveCellId:
      sattrs.add xlsxAttr("activeCellId", $sel.activeCellId)
    if sel.sqref != "": sattrs.add xlsxAttr("sqref", sel.sqref)
    e.emptyTag("selection", sattrs)
  e.closeTag("sheetView")

proc sheetKeptRels(doc: XlsxDoc, s: XlsxWSheet): seq[XlsxRelEntry] =
  ## Carried sheet rels minus hyperlinks (regenerated from the model;
  ## drawing/table/comment entries keep their source ids).
  let owner = "xl/worksheets/sheet" & $s.sheetId & ".xml"
  for entry in doc.packageRels.getOrDefault(owner):
    if entry.relType.endsWith("/hyperlink"): continue
    result.add entry

proc sheetHyperlinkIds(doc: XlsxDoc, s: XlsxWSheet): seq[string] =
  ## `rIdH<n>` ids for external hyperlinks in sheet order, skipping
  ## ids reserved by surviving carried sheet rels. Both the sheet
  ## XML and its rels part mint through here so ids always agree.
  var used = initTable[string, bool]()
  for entry in sheetKeptRels(doc, s):
    used[entry.id] = true
  var counter = 1
  for h in s.hyperlinks:
    if h.target == "": continue
    var id = "rIdH" & $counter
    while used.hasKey(id):
      inc counter
      id = "rIdH" & $counter
    used[id] = true
    inc counter
    result.add id

proc tableRelIds(doc: XlsxDoc, s: XlsxWSheet): seq[string] =
  ## `rIdT<n>` ids for authored tables in sheet order, skipping ids
  ## reserved by surviving carried sheet rels. Shared by the sheet
  ## XML `tableParts` block and the sheet rels part so ids agree.
  var used = initTable[string, bool]()
  for entry in sheetKeptRels(doc, s):
    used[entry.id] = true
  var counter = 1
  for t in s.tables:
    discard t
    var id = "rIdT" & $counter
    while used.hasKey(id):
      inc counter
      id = "rIdT" & $counter
    used[id] = true
    inc counter
    result.add id

proc writeTableXml(e: var XlsxEmit, t: XlsxTable) =
  ## One `xl/tables/table<N>.xml` part (excelize `addTable` shape):
  ## autoFilter (unless suppressed/headerless), tableColumns from
  ## authored names, tableStyleInfo.
  let (fc, fr, lc, lr) = parseMergeBounds(t.`ref`, "table")
  let headerRows = tableHeaderRows(t)
  let canonRef = joinCellName(fc, fr) & ":" & joinCellName(lc, lr)
  var attrs = xlsxAttr("id", $(if t.tableId != 0: t.tableId else: t.partNum)) &
    xlsxAttr("name", t.name) & xlsxAttr("displayName", t.name) &
    xlsxAttr("ref", canonRef)
  if t.totalsRowCount != 0:
    attrs.add xlsxAttr("totalsRowCount", $t.totalsRowCount)
    attrs.add xlsxAttr("totalsRowShown", "1")
  if t.hasHeaderRowCount or (t.hasShowHeaderRow and not t.showHeaderRow):
    attrs.add xlsxAttr("headerRowCount", $headerRows)
  e.decl()
  e.openTag("table",
    xlsxAttr("xmlns",
      "http://schemas.openxmlformats.org/spreadsheetml/2006/main") & attrs)
  if not t.noAutoFilter and headerRows > 0:
    let afRef = if t.autoFilterRef != "": t.autoFilterRef
      else: joinCellName(fc, fr) & ":" &
        joinCellName(lc, lr - t.totalsRowCount)
    e.emptyTag("autoFilter", xlsxAttr("ref", afRef))
  e.openTag("tableColumns", xlsxAttr("count", $t.columns.len))
  for i, c in t.columns:
    e.emptyTag("tableColumn",
      xlsxAttr("id", $(i + 1)) & xlsxAttr("name", c.name))
  e.closeTag("tableColumns")
  var sattrs = ""
  if t.styleName != "": sattrs.add xlsxAttr("name", t.styleName)
  if t.showFirstColumn: sattrs.add xlsxAttr("showFirstColumn", "1")
  if t.showLastColumn: sattrs.add xlsxAttr("showLastColumn", "1")
  if t.hasShowRowStripes:
    sattrs.add xlsxAttr("showRowStripes",
      if t.showRowStripes: "1" else: "0")
  if t.showColumnStripes: sattrs.add xlsxAttr("showColumnStripes", "1")
  e.emptyTag("tableStyleInfo", sattrs)
  e.closeTag("table")

proc xel(tag: string, children: seq[XmlNode] = @[],
    attrs = initOrderedTable[string, string]()): XmlNode =
  XmlNode(kind: xnElement, tag: tag, attrs: attrs, children: children)

proc xelText(tag, text: string): XmlNode =
  XmlNode(kind: xnElement, tag: tag,
    children: @[XmlNode(kind: xnText, text: text)])

proc xattrsOf(pairs: openArray[tuple[k, v: string]]): OrderedTable[string, string] =
  result = initOrderedTable[string, string]()
  for (k, v) in pairs:
    result[k] = v

proc drawingNums(doc: XlsxDoc): Table[string, int] =
  ## Fresh drawing part numbers per sheet name (only sheets whose
  ## pictures need a new drawing part), skipping carried numbers.
  var used = initTable[int, bool]()
  for name in doc.rawParts.keys:
    if name.startsWith("xl/drawings/drawing"):
      let n = partNumAfter(name, "drawing")
      if n > 0: used[n] = true
  for owner, entries in doc.packageRels:
    discard owner
    for e in entries:
      if e.relType.endsWith("/drawing"):
        let n = partNumAfter(e.target, "drawing")
        if n > 0: used[n] = true
  var counter = 1
  for s in doc.sheets:
    if (s.pictures.len == 0 and s.charts.len == 0) or
        s.isChartSheet: continue
    let (found, _) = carriedDrawingPath(doc, s)
    if found: continue
    while used.hasKey(counter): inc counter
    result[s.name] = counter
    used[counter] = true
    inc counter

proc sheetDrawingRelId(doc: XlsxDoc, s: XlsxWSheet): string =
  ## Generated sheet->drawing rel id (`rIdD<n>` skipping kept,
  ## hyperlink, and table ids), shared by sheet XML and sheet rels.
  var used = initTable[string, bool]()
  for e in sheetKeptRels(doc, s):
    used[e.id] = true
  for id in sheetHyperlinkIds(doc, s):
    used[id] = true
  for id in tableRelIds(doc, s):
    used[id] = true
  var counter = 1
  while true:
    let id = "rIdD" & $counter
    inc counter
    if not used.hasKey(id): return id

proc pictureAnchorNode(pic: XlsxPicture, relId: string,
    cnvId: int): XmlNode =
  ## One `xdr:oneCellAnchor` for an authored picture.
  let (col, row) = splitCellRef(pic.cell)
  let fromNode = xel("xdr:from", @[
    xelText("xdr:col", $(col - 1)),
    xelText("xdr:colOff", $pic.offsetXEmu),
    xelText("xdr:row", $(row - 1)),
    xelText("xdr:rowOff", $pic.offsetYEmu)])
  let picNode = xel("pic:pic", @[
    xel("pic:nvPicPr", @[
      xel("pic:cNvPr", @[], xattrsOf(@[
        ("id", $cnvId), ("name", pic.name)])),
      xel("pic:cNvPicPr")]),
    xel("pic:blipFill", @[
      xel("a:blip", @[], xattrsOf(@[("r:embed", relId)])),
      xel("a:stretch", @[xel("a:fillRect")])]),
    xel("pic:spPr", @[
      xel("a:xfrm", @[
        xel("a:off", @[], xattrsOf(@[("x", "0"), ("y", "0")])),
        xel("a:ext", @[], xattrsOf(@[
          ("cx", $pic.widthEmu), ("cy", $pic.heightEmu)]))]),
      xel("a:prstGeom", @[xel("a:avLst")],
        xattrsOf(@[("prst", "rect")]))]),
    ], xattrsOf(@[
      ("xmlns:pic",
        "http://schemas.openxmlformats.org/drawingml/2006/picture")]))
  let graphicNode = xel("xdr:graphic", @[
    xel("a:graphicData", @[picNode], xattrsOf(@[
      ("uri", "http://schemas.openxmlformats.org/drawingml/2006/picture")]))])
  let extNode = xel("xdr:ext", @[], xattrsOf(@[
    ("cx", $pic.widthEmu), ("cy", $pic.heightEmu)]))
  xel("xdr:oneCellAnchor", @[fromNode, graphicNode, extNode])

proc maxCnvId(n: XmlNode): int =
  ## Largest `pic:cNvPr/@id` in a drawing tree, 0 when none.
  if n == nil or n.kind != xnElement: return 0
  if localName(n.tag) == "cNvPr":
    let raw = n.getAttr("id")
    if raw != "":
      try: result = max(result, parseInt(raw))
      except ValueError: discard
  for c in n.children:
    result = max(result, maxCnvId(c))

proc drawingBytesOf(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc chartAnchorNode(ch: XlsxChart, relId: string): XmlNode ## forward

proc buildDrawingPart(doc: XlsxDoc, s: XlsxWSheet): tuple[
    path: string, data: seq[byte], rels: seq[XlsxRelEntry],
    merged: bool] =
  ## Drawing part bytes plus its rel entries for one sheet's authored
  ## pictures: fresh part, or anchors appended to the carried drawing
  ## (rels merged, existing entries verbatim).
  const relNs = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
  const xmlDecl = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
  var mediaOrder: seq[int] = @[]
  var mediaSeen = initTable[int, bool]()
  for p in s.pictures:
    if not mediaSeen.hasKey(p.mediaNum):
      mediaSeen[p.mediaNum] = true
      mediaOrder.add p.mediaNum
  proc mediaExt(num: int): string =
    for m in doc.authoredMedia:
      if m.num == num: return m.ext
    for p in s.pictures:
      if p.mediaNum == num: return p.ext
    "png"
  let (found, mpath) = carriedDrawingPath(doc, s)
  if found:
    let root = parsePartXml(doc.rawParts[mpath], mpath)
    if root == nil or root.kind != xnElement:
      raise newException(XlsxError, "bad drawing part: " & mpath)
    let carried = doc.packageRels.getOrDefault(mpath)
    var used = initTable[string, bool]()
    for e in carried:
      used[e.id] = true
    var relByMedia = initTable[int, string]()
    var counter = 1
    for num in mediaOrder:
      while true:
        let id = "rId" & $counter
        inc counter
        if not used.hasKey(id):
          used[id] = true
          relByMedia[num] = id
          break
    let baseId = maxCnvId(root)
    for i, p in s.pictures:
      root.children.add pictureAnchorNode(p, relByMedia[p.mediaNum],
        baseId + i + 1)
    var relByChart = initTable[int, string]()
    for ch in s.charts:
      while true:
        let cid = "rId" & $counter
        inc counter
        if not used.hasKey(cid):
          used[cid] = true
          relByChart[ch.chartNum] = cid
          break
      root.children.add chartAnchorNode(ch, relByChart[ch.chartNum])
    result.path = mpath
    result.data = drawingBytesOf(xmlDecl & toXml(root))
    result.rels = carried
    for num in mediaOrder:
      result.rels.add XlsxRelEntry(id: relByMedia[num],
        target: "../media/image" & $num & "." & mediaExt(num),
        relType: relNs & "/image")
    for ch in s.charts:
      result.rels.add XlsxRelEntry(id: relByChart[ch.chartNum],
        target: "../charts/chart" & $ch.chartNum & ".xml",
        relType: relNs & "/chart")
    result.merged = true
    return
  let num = drawingNums(doc).getOrDefault(s.name, 1)
  result.path = "xl/drawings/drawing" & $num & ".xml"
  var relByMedia = initTable[int, string]()
  for i, mn in mediaOrder:
    relByMedia[mn] = "rId" & $(i + 1)
  var anchors: seq[XmlNode] = @[]
  for i, p in s.pictures:
    anchors.add pictureAnchorNode(p, relByMedia[p.mediaNum], i + 1)
  var relByChart = initTable[int, string]()
  for ci, ch in s.charts:
    let cid = "rId" & $(mediaOrder.len + ci + 1)
    relByChart[ch.chartNum] = cid
    anchors.add chartAnchorNode(ch, cid)
  let root = xel("xdr:wsDr", anchors, xattrsOf(@[
    ("xmlns:xdr",
      "http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing"),
    ("xmlns:a", "http://schemas.openxmlformats.org/drawingml/2006/main")]))
  result.data = drawingBytesOf(xmlDecl & toXml(root))
  for mn in mediaOrder:
    result.rels.add XlsxRelEntry(id: relByMedia[mn],
      target: "../media/image" & $mn & "." & mediaExt(mn),
      relType: relNs & "/image")
  for ch in s.charts:
    result.rels.add XlsxRelEntry(id: relByChart[ch.chartNum],
      target: "../charts/chart" & $ch.chartNum & ".xml",
      relType: relNs & "/chart")
  result.merged = false

proc sheetUsedRelIds(doc: XlsxDoc, s: XlsxWSheet): Table[string, bool] =
  ## Rel ids reserved by kept/hyperlink/table entries on a sheet, for
  ## prefixed allocators (`rIdC`/`rIdV`/`rIdD` namespaces are disjoint
  ## from each other but must dodge carried generic ids).
  for e in sheetKeptRels(doc, s):
    result[e.id] = true
  for id in sheetHyperlinkIds(doc, s):
    result[id] = true
  for id in tableRelIds(doc, s):
    result[id] = true

proc allocPrefixedRelId(used: var Table[string, bool],
    prefix: string): string =
  var counter = 1
  while true:
    let id = prefix & $counter
    inc counter
    if not used.hasKey(id):
      used[id] = true
      return id

proc sheetCommentsRelId(doc: XlsxDoc, s: XlsxWSheet): string =
  var used = sheetUsedRelIds(doc, s)
  allocPrefixedRelId(used, "rIdC")

proc sheetLegacyRelId(doc: XlsxDoc, s: XlsxWSheet): string =
  var used = sheetUsedRelIds(doc, s)
  allocPrefixedRelId(used, "rIdV")

proc commentShapeNode(c: XlsxComment, shapeId: int): XmlNode =
  ## One VML note shape (excelize `addFormCtrlShape` note parity,
  ## authored here): textbox with author/text, clientData anchor.
  let (col, row) = splitCellRef(c.cell)
  let col0 = col - 1
  let row0 = row - 1
  let widthPt = if c.widthPt > 0: c.widthPt else: 108.0
  let heightPt = if c.heightPt > 0: c.heightPt else: 59.25
  let rightCol = col0 + max(1, int(round(widthPt / 48.0)))
  let bottomRow = row0 + max(1, int(round(heightPt / 15.0)))
  let anchor = $col0 & ", 23, " & $row0 & ", 0, " & $rightCol &
    ", 23, " & $bottomRow & ", 0"
  let style = "position:absolute;margin-left:" & $float(col0 * 48 + 23) &
    "pt;margin-top:" & $float(row0 * 15) & "pt;width:" & $widthPt &
    "pt;height:" & $heightPt & ";z-index:1;visibility:hidden"
  let fontText = (if c.author != "": c.author & ":\n" else: "") & c.text
  xel("v:shape", @[
    xel("v:fill", @[], xattrsOf(@[("color2", "#ffffe1")])),
    xel("v:shadow", @[], xattrsOf(@[
      ("color", "black"), ("obscured", "t")])),
    xel("v:path", @[], xattrsOf(@[("o:connecttype", "none")])),
    xel("v:textbox", @[
      xel("div", @[
        xel("font", @[XmlNode(kind: xnText, text: fontText)],
          xattrsOf(@[("face", "Calibri"), ("color", "#000000")]))
        ], xattrsOf(@[("style", "text-align:left")]))
      ], xattrsOf(@[("style", "mso-fit-shape-to-text:t")])),
    xel("v:clientData", @[
      xel("x:MoveWithCells"),
      xel("x:SizeWithCells"),
      xelText("x:Anchor", anchor),
      xelText("x:AutoFill", "False"),
      xelText("x:Row", $row0),
      xelText("x:Column", $col0),
      xel("x:Visible")
      ], xattrsOf(@[("ObjectType", "Note")]))
    ], xattrsOf(@[
      ("id", "_x0000_s" & $shapeId), ("type", "#_x0000_t202"),
      ("style", style), ("fillcolor", "#ffffe1"),
      ("o:insetmode", "auto")]))

proc maxShapeId(n: XmlNode): int =
  ## Largest `_x0000_s<N>` shape id in a VML tree, 0 when none.
  if n == nil or n.kind != xnElement: return 0
  if localName(n.tag) == "shape":
    let raw = n.getAttr("id")
    if raw.startsWith("_x0000_s"):
      try: result = max(result, parseInt(raw["_x0000_s".len .. ^1]))
      except ValueError: discard
  for c in n.children:
    result = max(result, maxShapeId(c))

const commentsXmlDecl = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"

proc buildCommentsPart(doc: XlsxDoc, s: XlsxWSheet): tuple[
    path: string, data: seq[byte]] =
  ## Comments part for a sheet's authored comments: fresh part, or
  ## appended into the carried part (authors deduped by name).
  let (_, found, cpath) = carriedCommentsPart(doc, s)
  if found:
    let root = parsePartXml(doc.rawParts[cpath], cpath)
    let authorsNode = firstChildL(root, "authors")
    let listNode = firstChildL(root, "commentList")
    if authorsNode == nil or listNode == nil:
      raise newException(XlsxError,
        "carried comments part is malformed: " & cpath)
    var authors: seq[string] = @[]
    for a in childElemsL(authorsNode, "author"):
      authors.add childText(a)
    for c in s.comments:
      var aid = -1
      for i, existing in authors:
        if existing == c.author:
          aid = i
          break
      if aid < 0:
        aid = authors.len
        authors.add c.author
        authorsNode.children.add xelText("author", c.author)
      listNode.children.add xel("comment", @[
        xel("text", @[xelText("t", c.text)])
        ], xattrsOf(@[("ref", c.cell), ("authorId", $aid)]))
    return (cpath, drawingBytesOf(commentsXmlDecl & toXml(root)))
  let num = commentsNums(doc).getOrDefault(s.name, 1)
  var authors: seq[string] = @[]
  var authorNodes: seq[XmlNode] = @[]
  var commentNodes: seq[XmlNode] = @[]
  for c in s.comments:
    var aid = -1
    for i, existing in authors:
      if existing == c.author:
        aid = i
        break
    if aid < 0:
      aid = authors.len
      authors.add c.author
      authorNodes.add xelText("author", c.author)
    commentNodes.add xel("comment", @[
      xel("text", @[xelText("t", c.text)])
      ], xattrsOf(@[("ref", c.cell), ("authorId", $aid)]))
  let root = xel("comments", @[
    xel("authors", authorNodes),
    xel("commentList", commentNodes)
    ], xattrsOf(@[("xmlns",
      "http://schemas.openxmlformats.org/spreadsheetml/2006/main")]))
  ("xl/comments/comment" & $num & ".xml",
    drawingBytesOf(commentsXmlDecl & toXml(root)))

proc buildVmlPart(doc: XlsxDoc, s: XlsxWSheet): tuple[
    path: string, data: seq[byte]] =
  ## VML drawing part for a sheet's authored comments: fresh part, or
  ## shapes appended past the carried max shape id.
  let (found, vpath) = carriedSheetPartPath(doc, s, s.legacyDrawingRid)
  if found:
    let root = parsePartXml(doc.rawParts[vpath], vpath)
    if root == nil or root.kind != xnElement:
      raise newException(XlsxError, "bad VML part: " & vpath)
    var base = maxShapeId(root)
    if base < 1025: base = 1025
    for i, c in s.comments:
      root.children.add commentShapeNode(c, base + 1 + i)
    return (vpath, drawingBytesOf(commentsXmlDecl & toXml(root)))
  let num = vmlNums(doc).getOrDefault(s.name, 1)
  var shapes: seq[XmlNode] = @[]
  for i, c in s.comments:
    shapes.add commentShapeNode(c, 1026 + i)
  let shapeType = xel("v:shapetype", @[
    xel("v:stroke", @[], xattrsOf(@[("joinstyle", "miter")])),
    xel("v:path", @[], xattrsOf(@[
      ("gradientshapeok", "t"), ("o:connecttype", "100"),
      ("o:extrusionok", "f")])),
    xel("v:handles", @[
      xel("v:h", @[], xattrsOf(@[("position", "#0"), ("y", "1")]))])
    ], xattrsOf(@[
      ("id", "_x0000_t202"), ("coordsize", "21600,21600"),
      ("o:spt", "202"), ("path", "m,l,21600r21600,l21600,xe")]))
  let layout = xel("o:shapelayout", @[
    xel("o:idmap", @[], xattrsOf(@[
      ("v:ext", "edit"), ("data", $s.sheetId)]))
    ], xattrsOf(@[("v:ext", "edit")]))
  var children: seq[XmlNode] = @[layout, shapeType]
  for sh in shapes:
    children.add sh
  let root = xel("xml", children, xattrsOf(@[
    ("xmlns:v", "urn:schemas-microsoft-com:vml"),
    ("xmlns:o", "urn:schemas-microsoft-com:office:office"),
    ("xmlns:x", "urn:schemas-microsoft-com:office:excel"),
    ("xmlns:mv", "http://macVmlSchemaUri")]))
  ("xl/drawings/vmlDrawing" & $num & ".vml",
    drawingBytesOf(commentsXmlDecl & toXml(root)))

proc buildThreadedPart(doc: XlsxDoc, s: XlsxWSheet): tuple[
    path: string, data: seq[byte]] =
  ## Threaded comments part: fresh, or authored comments appended to
  ## the carried part (existing threads verbatim).
  var nodes: seq[XmlNode] = @[]
  for c in s.threadedComments:
    var attrs = xattrsOf(@[("ref", c.`ref`), ("id", c.id),
      ("personId", c.personId)])
    if c.done: attrs["done"] = "1"
    nodes.add xel("threadedComment", @[xelText("text", c.text)], attrs)
  let (_, found, tpath) = carriedThreadedPart(doc, s)
  if found:
    let root = parsePartXml(doc.rawParts[tpath], tpath)
    if root == nil or root.kind != xnElement:
      raise newException(XlsxError, "bad threadedComments part: " & tpath)
    for nd in nodes:
      root.children.add nd
    return (tpath, drawingBytesOf(commentsXmlDecl & toXml(root)))
  let num = threadedNums(doc).getOrDefault(s.name, 1)
  let root = xel("ThreadedComments", nodes, xattrsOf(@[
    ("xmlns",
      "http://schemas.microsoft.com/office/spreadsheetml/2018/threadedcomments"),
    ("xmlns:x",
      "http://schemas.microsoft.com/office/spreadsheetml/2018/threadedcomments")]))
  ("xl/threadedComments/threadedComment" & $num & ".xml",
    drawingBytesOf(commentsXmlDecl & toXml(root)))

proc personsFullPath(doc: XlsxDoc): string =
  if doc.personsPart != "": doc.personsPart
  else: "xl/persons/person.xml"

proc buildPersonsPart(doc: XlsxDoc): tuple[path: string, data: seq[byte]] =
  ## Persons part regenerated from the builder person list.
  var nodes: seq[XmlNode] = @[]
  for p in doc.persons:
    var attrs = xattrsOf(@[("displayName", p.displayName), ("id", p.id)])
    if p.userId != "": attrs["userId"] = p.userId
    nodes.add xel("person", @[], attrs)
  let root = xel("personList", nodes, xattrsOf(@[
    ("xmlns",
      "http://schemas.microsoft.com/office/spreadsheetml/2018/threadedcomments"),
    ("xmlns:x",
      "http://schemas.microsoft.com/office/spreadsheetml/2018/threadedcomments")]))
  (personsFullPath(doc), drawingBytesOf(commentsXmlDecl & toXml(root)))

proc hasCarriedPersonRel(doc: XlsxDoc): bool =
  for e in doc.packageRels.getOrDefault("xl/workbook.xml"):
    if e.relType.endsWith("/person"): return true
  false

proc colorSpecNode(tag: string, spec: XlsxColorSpec): XmlNode =
  ## One color element node from a spec (sparklines emit attrs form).
  case spec.kind
  of "rgb":
    xel(tag, @[], xattrsOf(@[("rgb", spec.rgb)]))
  of "theme":
    var attrs = xattrsOf(@[("theme", $spec.theme)])
    if spec.tint != 0.0: attrs["tint"] = $spec.tint
    xel(tag, @[], attrs)
  of "indexed":
    xel(tag, @[], xattrsOf(@[("indexed", $spec.indexed)]))
  of "auto":
    xel(tag, @[], xattrsOf(@[("auto", "1")]))
  else:
    raise newException(XlsxError, "unknown color kind: " & spec.kind)

proc sparklineGroupNode(g: XlsxSparklineGroup): XmlNode =
  ## One `x14:sparklineGroup` element (reader inverse in `sheet.nim`).
  var attrs = initOrderedTable[string, string]()
  if g.hasManualMax: attrs["manualMax"] = $g.manualMax
  if g.hasManualMin: attrs["manualMin"] = $g.manualMin
  if g.lineWeight != 0.0: attrs["lineWeight"] = $g.lineWeight
  if g.sparkType != "": attrs["type"] = g.sparkType
  if g.dateAxis: attrs["dateAxis"] = "1"
  if g.displayEmptyCellsAs != "":
    attrs["displayEmptyCellsAs"] = g.displayEmptyCellsAs
  if g.markers: attrs["markers"] = "1"
  if g.high: attrs["high"] = "1"
  if g.low: attrs["low"] = "1"
  if g.first: attrs["first"] = "1"
  if g.last: attrs["last"] = "1"
  if g.negative: attrs["negative"] = "1"
  if g.displayXAxis: attrs["displayXAxis"] = "1"
  if g.displayHidden: attrs["displayHidden"] = "1"
  if g.minAxisType != "": attrs["minAxisType"] = g.minAxisType
  if g.maxAxisType != "": attrs["maxAxisType"] = g.maxAxisType
  if g.rightToLeft: attrs["rightToLeft"] = "1"
  var children: seq[XmlNode] = @[]
  if g.seriesColor.kind != "":
    children.add colorSpecNode("x14:colorSeries", g.seriesColor)
  if g.negativeColor.kind != "":
    children.add colorSpecNode("x14:colorNegative", g.negativeColor)
  if g.axisColor.kind != "":
    children.add colorSpecNode("x14:colorAxis", g.axisColor)
  if g.markersColor.kind != "":
    children.add colorSpecNode("x14:colorMarkers", g.markersColor)
  if g.firstColor.kind != "":
    children.add colorSpecNode("x14:colorFirst", g.firstColor)
  if g.lastColor.kind != "":
    children.add colorSpecNode("x14:colorLast", g.lastColor)
  if g.highColor.kind != "":
    children.add colorSpecNode("x14:colorHigh", g.highColor)
  if g.lowColor.kind != "":
    children.add colorSpecNode("x14:colorLow", g.lowColor)
  if g.dateRef != "":
    children.add xel("x14:dateAxis", @[xelText("xm:f", g.dateRef)])
  var slNodes: seq[XmlNode] = @[]
  for sp in g.sparklines:
    slNodes.add xel("x14:sparkline", @[
      xelText("xm:f", sp.dataRef), xelText("xm:sqref", sp.sqref)])
  children.add xel("x14:sparklines", slNodes)
  xel("x14:sparklineGroup", children, attrs)

const SparklineExtUri = "{05C77245-D1A6-4052-BA90-BEAB8FBC5F6F}"

proc buildSparklineExtLst(s: XlsxWSheet): string =
  ## Serialized `<extLst>` with authored groups merged into the
  ## carried sparkline ext when present (other ext children verbatim).
  var root: XmlNode
  var carried = ""
  for p in s.preserved:
    if p.tag == "extLst":
      carried = p.xml
      break
  var groupsNode: XmlNode = nil
  if carried != "":
    root = parsePartXml(drawingBytesOf(carried), "xl/worksheets/extLst")
    if root == nil or root.kind != xnElement:
      raise newException(XlsxError, "bad carried extLst")
    for ext in childElemsL(root, "ext"):
      if optAttr(ext, "uri") == SparklineExtUri:
        groupsNode = firstChildL(ext, "sparklineGroups")
        if groupsNode == nil:
          groupsNode = xel("x14:sparklineGroups")
          ext.children.add groupsNode
        break
    if groupsNode == nil:
      groupsNode = xel("x14:sparklineGroups")
      root.children.add xel("ext", @[groupsNode],
        xattrsOf(@[("uri", SparklineExtUri)]))
  else:
    groupsNode = xel("x14:sparklineGroups")
    root = xel("extLst", @[xel("ext", @[groupsNode],
      xattrsOf(@[("uri", SparklineExtUri)]))])
  for g in s.sparklines:
    groupsNode.children.add sparklineGroupNode(g)
  toXml(root)

proc authoredPivots(doc: XlsxDoc): seq[XlsxPivotTable] =
  ## All authored pivots in workbook (sheet, then authoring) order.
  for s in doc.sheets:
    for p in s.pivots:
      result.add p

proc pivotCellVal(doc: XlsxDoc, si, col, row: int): tuple[kind, text: string] =
  ## Cache-source typed value for one builder cell (m = blank).
  let key = cellKey(col, row)
  if not doc.sheets[si].cells.hasKey(key):
    return ("m", "")
  let cell = doc.sheets[si].cells[key]
  case cell.kind
  of wckString: ("s", cell.strVal)
  of wckNumber: ("n", cell.numRaw)
  of wckBool: ("b", if cell.boolVal: "1" else: "0")
  of wckDate: ("n", excelFloatStr(cell.dateSerial))
  of wckError: ("e", cell.errText)
  of wckFormula:
    if cell.cachedKind == "str" or
        (cell.cachedKind == "" and cell.cachedIsStr):
      ("s", cell.cachedVal)
    elif cell.cachedKind == "b":
      ("b", cell.cachedVal)
    elif cell.cachedKind == "e":
      ("e", cell.cachedVal)
    elif cell.cachedVal != "":
      ("n", cell.cachedVal)
    else:
      ("m", "")

proc buildPivotParts(doc: XlsxDoc, si: int, piv: XlsxPivotTable): tuple[
    defPath, recPath, tablePath: string, defData, recData,
    tableData: seq[byte]] =
  ## Cache definition/records and table definition bytes for one
  ## authored pivot, read from current builder cells at save time.
  const mainNs = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
  const relNsOff = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
  let (dfc, dfr, dlc, dlr) = parseMergeBounds(piv.options.dataRange, "pivot")
  let nFields = piv.headers.len
  let nRows = dlr - dfr
  var fieldItems: seq[seq[tuple[kind, text: string]]] = @[]
  var fieldIndex: seq[Table[string, int]] = @[]
  for fi in 0 ..< nFields:
    var items: seq[tuple[kind, text: string]] = @[]
    var index = initTable[string, int]()
    for row in dfr + 1 .. dlr:
      let (kind, text) = pivotCellVal(doc, si, dfc + fi, row)
      if kind == "m": continue
      let k = kind & ":" & text
      if not index.hasKey(k):
        index[k] = items.len
        items.add (kind, text)
    fieldItems.add items
    fieldIndex.add index
  # Cache definition.
  var cacheFieldNodes: seq[XmlNode] = @[]
  for fi, hn in piv.headers:
    var itemNodes: seq[XmlNode] = @[]
    for (kind, text) in fieldItems[fi]:
      itemNodes.add xel(kind, @[], xattrsOf(@[("v", text)]))
    cacheFieldNodes.add xel("cacheField", @[
      xel("sharedItems", itemNodes)
      ], xattrsOf(@[("name", hn), ("numFmtId", "0")]))
  let defRoot = xel("pivotCacheDefinition", @[
    xel("cacheSource", @[
      xel("worksheetSource", @[], xattrsOf(@[
        ("ref", piv.options.dataRange), ("sheet", piv.sheet)]))
      ], xattrsOf(@[("type", "worksheet")])),
    xel("cacheFields", cacheFieldNodes,
      xattrsOf(@[("count", $nFields)]))
    ], xattrsOf(@[
      ("xmlns", mainNs), ("xmlns:r", relNsOff), ("r:id", "rId1"),
      ("recordCount", $nRows), ("refreshOnLoad", "1"),
      ("saveData", "1")]))
  # Cache records.
  var recordNodes: seq[XmlNode] = @[]
  for row in dfr + 1 .. dlr:
    var cells: seq[XmlNode] = @[]
    for fi in 0 ..< nFields:
      let (kind, text) = pivotCellVal(doc, si, dfc + fi, row)
      if kind == "m":
        cells.add xel("m")
      else:
        cells.add xel("x", @[], xattrsOf(@[
          ("v", $fieldIndex[fi][kind & ":" & text])]))
    recordNodes.add xel("r", cells)
  let recRoot = xel("pivotCacheRecords", recordNodes,
    xattrsOf(@[("xmlns", mainNs)]))
  # Table definition.
  proc fieldIdxOf(name: string): int =
    for i, hn in piv.headers:
      if hn.cmpIgnoreCase(name) == 0: return i
    -1
  var pivotFieldNodes: seq[XmlNode] = @[]
  for fi in 0 ..< nFields:
    var attrs = initOrderedTable[string, string]()
    var role = ""
    for nm in piv.options.rowFields:
      if fieldIdxOf(nm) == fi: role = "axisRow"
    for nm in piv.options.colFields:
      if fieldIdxOf(nm) == fi: role = "axisCol"
    for nm in piv.options.filterFields:
      if fieldIdxOf(nm) == fi: role = "axisPage"
    var isData = false
    for df in piv.options.dataFields:
      if fieldIdxOf(df.field) == fi: isData = true
    if role != "":
      attrs["axis"] = role
      attrs["sortType"] = "manual"
      if role != "axisPage":
        attrs["outline"] = "1"
        attrs["subtotalTop"] = "0"
    elif isData:
      attrs["defaultSubtotal"] = "0"
    attrs["showAll"] = "0"
    pivotFieldNodes.add xel("pivotField", @[], attrs)
  var tableChildren: seq[XmlNode] = @[]
  let (pfc, pfr, plc, plr) = parseMergeBounds(piv.options.pivotRange, "pivot")
  let firstHeader = 1 + piv.options.filterFields.len
  let firstDataRow = firstHeader + 1 + (if piv.options.colFields.len > 0: 1 else: 0)
  let firstDataCol = piv.options.rowFields.len
  tableChildren.add xel("location", @[], xattrsOf(@[
    ("ref", canonRefStr(pfc, pfr, plc, plr)),
    ("firstHeaderRow", $firstHeader),
    ("firstDataRow", $firstDataRow),
    ("firstDataCol", $firstDataCol)]))
  tableChildren.add xel("pivotFields", pivotFieldNodes,
    xattrsOf(@[("count", $nFields)]))
  if piv.options.rowFields.len > 0:
    var rfNodes: seq[XmlNode] = @[]
    for nm in piv.options.rowFields:
      rfNodes.add xel("field", @[], xattrsOf(@[("x", $fieldIdxOf(nm))]))
    tableChildren.add xel("rowFields", rfNodes,
      xattrsOf(@[("count", $rfNodes.len)]))
  let multiData = piv.options.dataFields.len > 1
  if piv.options.colFields.len > 0 or multiData:
    var cfNodes: seq[XmlNode] = @[]
    for nm in piv.options.colFields:
      cfNodes.add xel("field", @[], xattrsOf(@[("x", $fieldIdxOf(nm))]))
    if multiData:
      cfNodes.add xel("field", @[], xattrsOf(@[("x", "-2")]))
    tableChildren.add xel("colFields", cfNodes,
      xattrsOf(@[("count", $cfNodes.len)]))
  if piv.options.filterFields.len > 0:
    var pfNodes: seq[XmlNode] = @[]
    for nm in piv.options.filterFields:
      pfNodes.add xel("pageField", @[],
        xattrsOf(@[("fld", $fieldIdxOf(nm))]))
    tableChildren.add xel("pageFields", pfNodes,
      xattrsOf(@[("count", $pfNodes.len)]))
  var dfNodes: seq[XmlNode] = @[]
  for df in piv.options.dataFields:
    var sub = if df.subtotal == "": "sum" else: df.subtotal.toLowerAscii()
    if sub == "countnums": sub = "countNums"
    elif sub == "stddevp": sub = "stdDevp"
    elif sub == "stddev": sub = "stdDev"
    elif sub == "varp": sub = "varp"
    let dname = if df.name != "": df.name
      else:
        var cap = sub
        if cap.len > 0:
          cap[0] = chr(ord(cap[0]) - 32)
        cap & " of " & df.field
    var dattrs = xattrsOf(@[
      ("name", dname), ("fld", $fieldIdxOf(df.field)),
      ("subtotal", sub), ("baseField", "0"), ("baseItem", "0")])
    if df.numFmtId != 0: dattrs["numFmtId"] = $df.numFmtId
    dfNodes.add xel("dataField", @[], dattrs)
  tableChildren.add xel("dataFields", dfNodes,
    xattrsOf(@[("count", $dfNodes.len)]))
  tableChildren.add xel("pivotTableStyleInfo", @[], xattrsOf(@[
    ("name", if piv.options.styleName != "": piv.options.styleName
      else: "PivotStyleLight9"),
    ("showRowHeaders", "1"), ("showColHeaders", "1"),
    ("showRowStripes", "0"), ("showColStripes", "0")]))
  var tAttrs = xattrsOf(@[
    ("xmlns", mainNs), ("xmlns:r", relNsOff),
    ("name", piv.name), ("cacheId", $piv.cacheId),
    ("dataCaption", "Values")])
  if piv.options.hasRowGrandTotals:
    tAttrs["rowGrandTotals"] = if piv.options.rowGrandTotals: "1" else: "0"
  if piv.options.hasColGrandTotals:
    tAttrs["colGrandTotals"] = if piv.options.colGrandTotals: "1" else: "0"
  let tableRoot = xel("pivotTableDefinition", tableChildren, tAttrs)
  result.defPath = "xl/pivotCache/pivotCacheDefinition" & $piv.defNum & ".xml"
  result.recPath = "xl/pivotCache/pivotCacheRecords" & $piv.defNum & ".xml"
  result.tablePath = "xl/pivotTables/pivotTable" & $piv.tableNum & ".xml"
  result.defData = drawingBytesOf(commentsXmlDecl & toXml(defRoot))
  result.recData = drawingBytesOf(commentsXmlDecl & toXml(recRoot))
  result.tableData = drawingBytesOf(commentsXmlDecl & toXml(tableRoot))

proc pivotRelIds(doc: XlsxDoc, s: XlsxWSheet): seq[string] =
  ## `rIdPT<n>` sheet rel ids for authored pivots in sheet order.
  var used = sheetUsedRelIds(doc, s)
  for t in s.tables:
    discard t
  var counter = 1
  for p in s.pivots:
    discard p
    var id = "rIdPT" & $counter
    while used.hasKey(id):
      inc counter
      id = "rIdPT" & $counter
    used[id] = true
    inc counter
    result.add id

proc quoteSheetName(name: string): string =
  ## Chart ref sheet quoting (bare when a plain identifier).
  var plain = name.len > 0 and name[0] in {'A' .. 'Z', 'a' .. 'z', '_'}
  if plain:
    for ch in name:
      if ch notin {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '_', '.'}:
        plain = false
        break
  if plain:
    try:
      discard splitCellRef(name)
      plain = false # looks like a ref: quote it
    except XlsxError:
      discard
  if plain: name
  else: "'" & name.replace("'", "''") & "'"

proc absRefStr(sheet: string, fc, fr, lc, lr: int): string =
  ## Absolute chart ref (`Sheet!$B$2:$B$5`).
  proc cellRef(c, r: int): string = "$" & columnNumberToName(c) & "$" & $r
  result = quoteSheetName(sheet) & "!" & cellRef(fc, fr)
  if fc != lc or fr != lr:
    result.add ":" & cellRef(lc, lr)

proc chartAnchorNode(ch: XlsxChart, relId: string): XmlNode =
  ## One `xdr:twoCellAnchor` for an authored chart.
  let (fc, fr) = splitCellRef(ch.fromCell)
  let (tc, tr) = splitCellRef(ch.toCell)
  proc corner(tag: string, col, row: int): XmlNode =
    xel(tag, @[
      xelText("xdr:col", $(col - 1)),
      xelText("xdr:colOff", "0"),
      xelText("xdr:row", $(row - 1)),
      xelText("xdr:rowOff", "0")])
  xel("xdr:twoCellAnchor", @[
    corner("xdr:from", fc, fr),
    corner("xdr:to", tc, tr),
    xel("xdr:graphic", @[
      xel("a:graphicData", @[
        xel("c:chart", @[], xattrsOf(@[
          ("xmlns:c",
            "http://schemas.openxmlformats.org/drawingml/2006/chart"),
          ("r:id", relId)]))
        ], xattrsOf(@[
          ("uri",
            "http://schemas.openxmlformats.org/drawingml/2006/chart")]))]),
    xel("xdr:clientData")
    ])

proc buildChartPart(doc: XlsxDoc, si: int, ch: XlsxChart): seq[byte] =
  ## `xl/charts/chart<N>.xml` bytes: series caches read from current
  ## builder cells (headers/categories/values snapshot at save).
  const chartNs = "http://schemas.openxmlformats.org/drawingml/2006/chart"
  const mainNs = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
  discard mainNs
  let sheetName = doc.sheets[si].name
  let (dfc, dfr, dlc, dlr) = parseMergeBounds(ch.dataRange, "chart")
  let nRows = dlr - dfr
  var catCol = dfc
  var catRow0 = dfr + 1
  if ch.categoriesRange != "":
    let (cfc, cfr, _, _) = parseMergeBounds(ch.categoriesRange, "chart")
    catCol = cfc
    catRow0 = cfr
  var catKinds: seq[string] = @[]
  var catTexts: seq[string] = @[]
  var allNum = true
  for i in 0 ..< nRows:
    let (kind, text) = pivotCellVal(doc, si, catCol, catRow0 + i)
    catKinds.add kind
    catTexts.add text
    if kind != "n" and kind != "m": allNum = false
  if nRows == 0: allNum = false
  proc catNode(): XmlNode =
    if allNum:
      var pts: seq[XmlNode] = @[]
      for i in 0 ..< nRows:
        if catKinds[i] == "m": continue
        pts.add xel("c:pt", @[xelText("c:v", catTexts[i])],
          xattrsOf(@[("idx", $i)]))
      xel("c:numRef", @[
        xelText("c:f", absRefStr(sheetName, catCol, catRow0,
          catCol, catRow0 + nRows - 1)),
        xel("c:numCache", @[
          xel("c:formatCode", @[XmlNode(kind: xnText, text: "General")]),
          xel("c:ptCount", @[], xattrsOf(@[("val", $nRows)]))
          ] & pts)
        ])
    else:
      var pts: seq[XmlNode] = @[]
      for i in 0 ..< nRows:
        let t = if catKinds[i] == "b":
          (if catTexts[i] == "1": "TRUE" else: "FALSE")
        else: catTexts[i]
        pts.add xel("c:pt", @[xelText("c:v", t)],
          xattrsOf(@[("idx", $i)]))
      xel("c:strRef", @[
        xelText("c:f", absRefStr(sheetName, catCol, catRow0,
          catCol, catRow0 + nRows - 1)),
        xel("c:strCache", @[
          xel("c:ptCount", @[], xattrsOf(@[("val", $nRows)]))
          ] & pts)
        ])
  let catN = catNode()
  var serNodes: seq[XmlNode] = @[]
  var sIdx = 0
  for col in dfc + 1 .. dlc:
    let hKey = cellKey(col, dfr)
    let sName = if doc.sheets[si].cells.hasKey(hKey) and
        doc.sheets[si].cells[hKey].kind == wckString and
        doc.sheets[si].cells[hKey].strVal != "":
      doc.sheets[si].cells[hKey].strVal
    else:
      "Series" & $(sIdx + 1)
    var valPts: seq[XmlNode] = @[]
    for i in 0 ..< nRows:
      let (kind, text) = pivotCellVal(doc, si, col, dfr + 1 + i)
      if kind != "n": continue
      valPts.add xel("c:pt", @[xelText("c:v", text)],
        xattrsOf(@[("idx", $i)]))
    var serChildren: seq[XmlNode] = @[
      xel("c:idx", @[], xattrsOf(@[("val", $sIdx)])),
      xel("c:order", @[], xattrsOf(@[("val", $sIdx)])),
      xel("c:tx", @[
        xel("c:strRef", @[
          xelText("c:f", absRefStr(sheetName, col, dfr, col, dfr)),
          xel("c:strCache", @[
            xel("c:ptCount", @[], xattrsOf(@[("val", "1")])),
            xel("c:pt", @[xelText("c:v", sName)],
              xattrsOf(@[("idx", "0")]))
            ])
          ])
        ]),
      xel("c:cat", @[catN]),
      xel("c:val", @[
        xel("c:numRef", @[
          xelText("c:f", absRefStr(sheetName, col, dfr + 1, col, dlr)),
          xel("c:numCache", @[
            xel("c:formatCode", @[XmlNode(kind: xnText, text: "General")]),
            xel("c:ptCount", @[], xattrsOf(@[("val", $nRows)]))
            ] & valPts)
          ])
        ])
      ]
    if ch.chartType == "line":
      serChildren.add xel("c:smooth", @[], xattrsOf(@[("val", "0")]))
    serNodes.add xel("c:ser", serChildren)
    inc sIdx
  let chartElemName = case ch.chartType
    of "bar": "c:barChart"
    of "col": "c:barChart"
    of "area": "c:areaChart"
    else: "c:lineChart"
  var chartChildren: seq[XmlNode] = @[]
  if ch.chartType in ["line", "area"]:
    chartChildren.add xel("c:grouping", @[], xattrsOf(@[("val", "standard")]))
  elif ch.chartType == "bar":
    chartChildren.add xel("c:barDir", @[], xattrsOf(@[("val", "bar")]))
    chartChildren.add xel("c:grouping", @[], xattrsOf(@[("val", "standard")]))
  else: # col
    chartChildren.add xel("c:barDir", @[], xattrsOf(@[("val", "col")]))
    chartChildren.add xel("c:grouping", @[], xattrsOf(@[("val", "standard")]))
  chartChildren.add xel("c:varyColors", @[], xattrsOf(@[("val", "0")]))
  for sn in serNodes:
    chartChildren.add sn
  chartChildren.add xel("c:axId", @[], xattrsOf(@[("val", "111111111")]))
  chartChildren.add xel("c:axId", @[], xattrsOf(@[("val", "222222222")]))
  let plotArea = xel("c:plotArea", @[
    xel("c:layout"),
    xel(chartElemName, chartChildren),
    xel("c:catAx", @[
      xel("c:axId", @[], xattrsOf(@[("val", "111111111")])),
      xel("c:scaling", @[
        xel("c:orientation", @[], xattrsOf(@[("val", "minMax")]))]),
      xel("c:delete", @[], xattrsOf(@[("val", "0")])),
      xel("c:axPos", @[], xattrsOf(@[("val", "b")])),
      xel("c:crossAx", @[], xattrsOf(@[("val", "222222222")]))
      ]),
    xel("c:valAx", @[
      xel("c:axId", @[], xattrsOf(@[("val", "222222222")])),
      xel("c:scaling", @[
        xel("c:orientation", @[], xattrsOf(@[("val", "minMax")]))]),
      xel("c:delete", @[], xattrsOf(@[("val", "0")])),
      xel("c:axPos", @[], xattrsOf(@[("val", "l")])),
      xel("c:majorGridlines"),
      xel("c:crossAx", @[], xattrsOf(@[("val", "111111111")])),
      xel("c:crossBetween", @[], xattrsOf(@[("val", "between")]))
      ])
    ])
  var chartKids: seq[XmlNode] = @[]
  if ch.title != "":
    chartKids.add xel("c:title", @[
      xel("c:tx", @[
        xel("c:rich", @[
          xel("a:bodyPr"),
          xel("a:lstStyle"),
          xel("a:p", @[
            xel("a:pPr", @[xel("a:defRPr")]),
            xel("a:r", @[
              xel("a:rPr", @[], xattrsOf(@[("lang", "en-US")])),
              xelText("a:t", ch.title)
              ])
            ])
          ])
        ]),
      xel("c:overlay", @[], xattrsOf(@[("val", "0")]))
      ])
  chartKids.add xel("c:autoTitleDeleted", @[],
    xattrsOf(@[("val", if ch.title != "": "0" else: "1")]))
  chartKids.add plotArea
  let showLegend = if ch.hasLegend: ch.legend else: true
  if showLegend:
    chartKids.add xel("c:legend", @[
      xel("c:legendPos", @[], xattrsOf(@[("val", "b")])),
      xel("c:layout"),
      xel("c:overlay", @[], xattrsOf(@[("val", "0")]))
      ])
  chartKids.add xel("c:plotVisOnly", @[], xattrsOf(@[("val", "1")]))
  var spaceKids: seq[XmlNode] = @[]
  if doc.date1904:
    spaceKids.add xel("c:date1904", @[], xattrsOf(@[("val", "1")]))
  if ch.style != 0:
    spaceKids.add xel("c:style", @[], xattrsOf(@[("val", $ch.style)]))
  spaceKids.add xel("c:chart", chartKids)
  let root = xel("c:chartSpace", spaceKids, xattrsOf(@[
    ("xmlns:c", chartNs),
    ("xmlns:a", "http://schemas.openxmlformats.org/drawingml/2006/main"),
    ("xmlns:r",
      "http://schemas.openxmlformats.org/officeDocument/2006/relationships")]))
  drawingBytesOf(commentsXmlDecl & toXml(root))

proc writeSheetXml(e: var XlsxEmit, doc: var XlsxDoc, si: int) =
  let s = doc.sheets[si]
  e.decl()
  var wsRootAttrs = xlsxAttr("xmlns",
      "http://schemas.openxmlformats.org/spreadsheetml/2006/main") &
    xlsxAttr("xmlns:r",
      "http://schemas.openxmlformats.org/officeDocument/2006/relationships")
  for p in s.preserved:
    if p.tag == "extLst":
      wsRootAttrs.add xlsxAttr("xmlns:x14",
        "http://schemas.microsoft.com/office/spreadsheetml/2009/9/main")
      wsRootAttrs.add xlsxAttr("xmlns:xm",
        "http://schemas.microsoft.com/office/excel/2006/main")
    if p.tag == "AlternateContent":
      wsRootAttrs.add xlsxAttr("xmlns:mc",
        "http://schemas.openxmlformats.org/markup-compatibility/2006")
  if s.sparklines.len > 0 and "xmlns:x14" notin wsRootAttrs:
    wsRootAttrs.add xlsxAttr("xmlns:x14",
      "http://schemas.microsoft.com/office/spreadsheetml/2009/9/main")
    wsRootAttrs.add xlsxAttr("xmlns:xm",
      "http://schemas.microsoft.com/office/excel/2006/main")
  e.openTag("worksheet", wsRootAttrs)
  if s.hasPr:
    var pattrs = ""
    if s.pr.syncHorizontal: pattrs.add xlsxAttr("syncHorizontal", "1")
    if s.pr.syncVertical: pattrs.add xlsxAttr("syncVertical", "1")
    if s.pr.syncRef != "": pattrs.add xlsxAttr("syncRef", s.pr.syncRef)
    if s.pr.transitionEvaluation:
      pattrs.add xlsxAttr("transitionEvaluation", "1")
    if s.pr.transitionEntry: pattrs.add xlsxAttr("transitionEntry", "1")
    if s.pr.hasPublished:
      pattrs.add xlsxAttr("published", if s.pr.published: "1" else: "0")
    if s.pr.codeName != "": pattrs.add xlsxAttr("codeName", s.pr.codeName)
    if s.pr.filterMode: pattrs.add xlsxAttr("filterMode", "1")
    if s.pr.hasEnableFormatConditionsCalculation:
      pattrs.add xlsxAttr("enableFormatConditionsCalculation",
        if s.pr.enableFormatConditionsCalculation: "1" else: "0")
    let hasChild = s.pr.hasTabColor or s.pr.hasOutlinePr or
      s.pr.hasPageSetUpPr
    if not hasChild:
      e.emptyTag("sheetPr", pattrs)
    else:
      e.openTag("sheetPr", pattrs)
      if s.pr.hasTabColor:
        discard e.writeColorElem("tabColor", s.pr.tabColorSpec,
          s.pr.tabColor)
      if s.pr.hasOutlinePr:
        var oattrs = ""
        let ol = s.pr.outlinePr
        if ol.hasApplyStyles:
          oattrs.add xlsxAttr("applyStyles",
            if ol.applyStyles: "1" else: "0")
        if ol.hasSummaryBelow:
          oattrs.add xlsxAttr("summaryBelow",
            if ol.summaryBelow: "1" else: "0")
        if ol.hasSummaryRight:
          oattrs.add xlsxAttr("summaryRight",
            if ol.summaryRight: "1" else: "0")
        if ol.hasShowOutlineSymbols:
          oattrs.add xlsxAttr("showOutlineSymbols",
            if ol.showOutlineSymbols: "1" else: "0")
        e.emptyTag("outlinePr", oattrs)
      if s.pr.hasPageSetUpPr:
        var sattrs2 = ""
        if s.pr.pageSetUpPr.autoPageBreaks:
          sattrs2.add xlsxAttr("autoPageBreaks", "1")
        if s.pr.pageSetUpPr.fitToPage:
          sattrs2.add xlsxAttr("fitToPage", "1")
        e.emptyTag("pageSetUpPr", sattrs2)
      e.closeTag("sheetPr")
  let b = sheetBounds(s)
  if b.found:
    e.emptyTag("dimension", xlsxAttr("ref",
      joinCellName(b.minCol, b.minRow) & ":" &
      joinCellName(b.maxCol, b.maxRow)))
  else:
    e.emptyTag("dimension", xlsxAttr("ref", "A1"))
  e.openTag("sheetViews")
  if s.views.len > 0:
    for v in s.views:
      e.writeSheetView(v)
  else:
    let activeTab = if doc.bookViews.len > 0 and
        doc.bookViews[0].hasActiveTab: doc.bookViews[0].activeTab
      else: 0
    e.emptyTag("sheetView",
      xlsxAttr("tabSelected", if si == activeTab: "1" else: "0") &
      xlsxAttr("workbookViewId", "0"))
  e.closeTag("sheetViews")
  var fattrs = ""
  if s.formatPr.hasBaseColWidth and s.formatPr.baseColWidth != 0:
    fattrs.add xlsxAttr("baseColWidth", $s.formatPr.baseColWidth)
  if s.formatPr.hasDefaultColWidth:
    fattrs.add xlsxAttr("defaultColWidth", $s.formatPr.defaultColWidth)
  let drh = if s.formatPr.hasDefaultRowHeight:
    s.formatPr.defaultRowHeight else: 15.0
  fattrs.add xlsxAttr("defaultRowHeight", $drh)
  if s.formatPr.customHeight: fattrs.add xlsxAttr("customHeight", "1")
  if s.formatPr.zeroHeight: fattrs.add xlsxAttr("zeroHeight", "1")
  if s.formatPr.thickTop: fattrs.add xlsxAttr("thickTop", "1")
  if s.formatPr.thickBottom: fattrs.add xlsxAttr("thickBottom", "1")
  if s.formatPr.outlineLevelRow != 0:
    fattrs.add xlsxAttr("outlineLevelRow", $s.formatPr.outlineLevelRow)
  if s.formatPr.outlineLevelCol != 0:
    fattrs.add xlsxAttr("outlineLevelCol", $s.formatPr.outlineLevelCol)
  e.emptyTag("sheetFormatPr", fattrs)
  if s.cols.len > 0:
    e.openTag("cols")
    for c in s.cols:
      var attrs = xlsxAttr("min", $c.min) & xlsxAttr("max", $c.max)
      if c.hasWidth: attrs.add xlsxAttr("width", $c.width)
      if c.hidden: attrs.add xlsxAttr("hidden", "1")
      if c.bestFit: attrs.add xlsxAttr("bestFit", "1")
      if c.customWidth: attrs.add xlsxAttr("customWidth", "1")
      if c.outlineLevel != 0:
        attrs.add xlsxAttr("outlineLevel", $c.outlineLevel)
      if c.collapsed: attrs.add xlsxAttr("collapsed", "1")
      if c.hasStyle: attrs.add xlsxAttr("style", $c.styleIdx)
      if c.phonetic: attrs.add xlsxAttr("phonetic", "1")
      e.emptyTag("col", attrs)
    e.closeTag("cols")
  e.openTag("sheetData")
  var rowSet = initTable[int, bool]()
  for k in s.cells.keys:
    rowSet[keyColRow(k)[1]] = true
  for r in s.rowHeights.keys: rowSet[r] = true
  for r in s.rowHidden.keys: rowSet[r] = true
  for r in s.rowStyleIdxs.keys: rowSet[r] = true
  for r in s.rowCustomFormat.keys: rowSet[r] = true
  for r in s.rowProps.keys: rowSet[r] = true
  var rows: seq[int] = @[]
  for r in rowSet.keys: rows.add r
  rows.sort()
  for row in rows:
    var attrs = xlsxAttr("r", $row)
    if s.rowHidden.getOrDefault(row, false):
      attrs.add xlsxAttr("hidden", "1")
    if s.rowHeights.hasKey(row):
      attrs.add xlsxAttr("ht", $s.rowHeights[row])
    if s.rowStyleIdxs.hasKey(row) and s.rowStyleIdxs[row] > 0:
      attrs.add xlsxAttr("s", $s.rowStyleIdxs[row])
    if s.rowCustomFormat.getOrDefault(row, false):
      attrs.add xlsxAttr("customFormat", "1")
    if s.rowProps.hasKey(row):
      let rp = s.rowProps[row]
      if rp.spans != "": attrs.add xlsxAttr("spans", rp.spans)
      if rp.customHeight: attrs.add xlsxAttr("customHeight", "1")
      if rp.hasOutlineLevel:
        attrs.add xlsxAttr("outlineLevel", $rp.outlineLevel)
      if rp.collapsed: attrs.add xlsxAttr("collapsed", "1")
      if rp.thickTop: attrs.add xlsxAttr("thickTop", "1")
      if rp.thickBot: attrs.add xlsxAttr("thickBot", "1")
      if rp.ph: attrs.add xlsxAttr("ph", "1")
    e.openTag("row", attrs)
    var cellKeys: seq[int] = @[]
    for k in s.cells.keys:
      if keyColRow(k)[1] == row: cellKeys.add k
    cellKeys.sort()
    for key in cellKeys:
      let (col, _) = keyColRow(key)
      e.writeCell(doc, col, row, s.cells[key])
    e.closeTag("row")
  e.closeTag("sheetData")
  e.writePreserved(s, "sheetCalcPr")
  if s.hasSheetProtection:
    let sp = s.sheetProtection
    var sattrs = ""
    if sp.algorithmName != "": sattrs.add xlsxAttr("algorithmName", sp.algorithmName)
    if sp.password != "": sattrs.add xlsxAttr("password", sp.password)
    if sp.hashValue != "": sattrs.add xlsxAttr("hashValue", sp.hashValue)
    if sp.saltValue != "": sattrs.add xlsxAttr("saltValue", sp.saltValue)
    if sp.spinCount != 0: sattrs.add xlsxAttr("spinCount", $sp.spinCount)
    if sp.sheet: sattrs.add xlsxAttr("sheet", "1")
    if sp.objects: sattrs.add xlsxAttr("objects", "1")
    if sp.scenarios: sattrs.add xlsxAttr("scenarios", "1")
    if sp.formatCells: sattrs.add xlsxAttr("formatCells", "1")
    if sp.formatColumns: sattrs.add xlsxAttr("formatColumns", "1")
    if sp.formatRows: sattrs.add xlsxAttr("formatRows", "1")
    if sp.insertColumns: sattrs.add xlsxAttr("insertColumns", "1")
    if sp.insertRows: sattrs.add xlsxAttr("insertRows", "1")
    if sp.insertHyperlinks: sattrs.add xlsxAttr("insertHyperlinks", "1")
    if sp.deleteColumns: sattrs.add xlsxAttr("deleteColumns", "1")
    if sp.deleteRows: sattrs.add xlsxAttr("deleteRows", "1")
    if sp.selectLockedCells: sattrs.add xlsxAttr("selectLockedCells", "1")
    if sp.sort: sattrs.add xlsxAttr("sort", "1")
    if sp.autoFilter: sattrs.add xlsxAttr("autoFilter", "1")
    if sp.pivotTables: sattrs.add xlsxAttr("pivotTables", "1")
    if sp.selectUnlockedCells:
      sattrs.add xlsxAttr("selectUnlockedCells", "1")
    e.emptyTag("sheetProtection", sattrs)
  e.writePreserved(s, "protectedRanges")
  e.writePreserved(s, "scenarios")
  if s.hasAutoFilter:
    e.writeAutoFilter(s.autoFilter)
  if s.hasSortState:
    var sattrs = ""
    if s.sortState.columnSort: sattrs.add xlsxAttr("columnSort", "1")
    if s.sortState.caseSensitive:
      sattrs.add xlsxAttr("caseSensitive", "1")
    if s.sortState.sortMethod != "":
      sattrs.add xlsxAttr("sortMethod", s.sortState.sortMethod)
    sattrs.add xlsxAttr("ref", s.sortState.`ref`)
    if s.sortState.conditionsXml == "":
      e.emptyTag("sortState", sattrs)
    else:
      e.openTag("sortState", sattrs)
      e.addRaw(s.sortState.conditionsXml)
      e.closeTag("sortState")
  e.writePreserved(s, "dataConsolidate")
  e.writePreserved(s, "customSheetViews")
  if s.merges.len > 0:
    e.openTag("mergeCells", xlsxAttr("count", $s.merges.len))
    for m in s.merges:
      e.emptyTag("mergeCell", xlsxAttr("ref", m.`ref`))
    e.closeTag("mergeCells")
  if s.hasPhoneticPr:
    var pattrs = ""
    if s.phoneticPr.alignment != "":
      pattrs.add xlsxAttr("alignment", s.phoneticPr.alignment)
    if s.phoneticPr.hasFontId:
      pattrs.add xlsxAttr("fontId", $s.phoneticPr.fontId)
    if s.phoneticPr.phoneticType != "":
      pattrs.add xlsxAttr("type", s.phoneticPr.phoneticType)
    e.emptyTag("phoneticPr", pattrs)
  if s.conditionalFormats.len > 0:
    for b in s.conditionalFormats:
      e.openTag("conditionalFormatting", xlsxAttr("sqref", b.sqref))
      for r in b.rules:
        e.writeCfRule(r)
      e.closeTag("conditionalFormatting")
  if s.dataValidations.len > 0:
    e.openTag("dataValidations",
      xlsxAttr("count", $s.dataValidations.len))
    for dv in s.dataValidations:
      var attrs = ""
      if dv.dvType != "": attrs.add xlsxAttr("type", dv.dvType)
      if dv.operator != "": attrs.add xlsxAttr("operator", dv.operator)
      if dv.allowBlank: attrs.add xlsxAttr("allowBlank", "1")
      if dv.showDropDown: attrs.add xlsxAttr("showDropDown", "1")
      if dv.showErrorMessage:
        attrs.add xlsxAttr("showErrorMessage", "1")
      if dv.showInputMessage:
        attrs.add xlsxAttr("showInputMessage", "1")
      if dv.errorStyle != "": attrs.add xlsxAttr("errorStyle", dv.errorStyle)
      if dv.errorTitle != "": attrs.add xlsxAttr("errorTitle", dv.errorTitle)
      if dv.error != "": attrs.add xlsxAttr("error", dv.error)
      if dv.promptTitle != "":
        attrs.add xlsxAttr("promptTitle", dv.promptTitle)
      if dv.prompt != "": attrs.add xlsxAttr("prompt", dv.prompt)
      attrs.add xlsxAttr("sqref", dv.sqref)
      if dv.formula1 == "" and dv.formula2 == "":
        e.emptyTag("dataValidation", attrs)
      else:
        e.openTag("dataValidation", attrs)
        if dv.formula1 != "": e.elemNode("formula1", dv.formula1)
        if dv.formula2 != "": e.elemNode("formula2", dv.formula2)
        e.closeTag("dataValidation")
    e.closeTag("dataValidations")
  if s.hyperlinks.len > 0:
    # External links mint `rIdH1...` in first-seen order (same order
    # as the sheet `.rels` writer below, so ids agree).
    let hIds = sheetHyperlinkIds(doc, s)
    var hIdx = 0
    e.openTag("hyperlinks")
    for h in s.hyperlinks:
      var attrs = xlsxAttr("ref", h.cell)
      if h.display != "": attrs.add xlsxAttr("display", h.display)
      if h.tooltip != "": attrs.add xlsxAttr("tooltip", h.tooltip)
      if h.target != "":
        attrs.add xlsxAttr("r:id", hIds[hIdx])
        inc hIdx
      if h.location != "": attrs.add xlsxAttr("location", h.location)
      e.emptyTag("hyperlink", attrs)
    e.closeTag("hyperlinks")
  if s.hasPrintOptions:
    var attrs = ""
    if s.printOptions.gridLines: attrs.add xlsxAttr("gridLines", "1")
    if s.printOptions.gridLinesSet:
      attrs.add xlsxAttr("gridLinesSet", "1")
    if s.printOptions.headings: attrs.add xlsxAttr("headings", "1")
    if s.printOptions.horizontalCentered:
      attrs.add xlsxAttr("horizontalCentered", "1")
    if s.printOptions.verticalCentered:
      attrs.add xlsxAttr("verticalCentered", "1")
    e.emptyTag("printOptions", attrs)
  if s.hasPageMargins:
    e.emptyTag("pageMargins",
      xlsxAttr("left", $s.pageMargins.left) &
      xlsxAttr("right", $s.pageMargins.right) &
      xlsxAttr("top", $s.pageMargins.top) &
      xlsxAttr("bottom", $s.pageMargins.bottom) &
      xlsxAttr("header", $s.pageMargins.header) &
      xlsxAttr("footer", $s.pageMargins.footer))
  if s.hasPageSetup:
    let ps = s.pageSetup
    var attrs = ""
    if ps.blackAndWhite: attrs.add xlsxAttr("blackAndWhite", "1")
    if ps.cellComments != "": attrs.add xlsxAttr("cellComments", ps.cellComments)
    if ps.copies != 0: attrs.add xlsxAttr("copies", $ps.copies)
    if ps.draft: attrs.add xlsxAttr("draft", "1")
    if ps.errors != "": attrs.add xlsxAttr("errors", ps.errors)
    if ps.firstPageNumber != "":
      attrs.add xlsxAttr("firstPageNumber", ps.firstPageNumber)
    if ps.hasFitToHeight:
      attrs.add xlsxAttr("fitToHeight", $ps.fitToHeight)
    if ps.hasFitToWidth: attrs.add xlsxAttr("fitToWidth", $ps.fitToWidth)
    if ps.horizontalDpi != "":
      attrs.add xlsxAttr("horizontalDpi", ps.horizontalDpi)
    if ps.rid != "": attrs.add xlsxAttr("r:id", ps.rid)
    if ps.orientation != "": attrs.add xlsxAttr("orientation", ps.orientation)
    if ps.pageOrder != "": attrs.add xlsxAttr("pageOrder", ps.pageOrder)
    if ps.paperHeight != "": attrs.add xlsxAttr("paperHeight", ps.paperHeight)
    if ps.hasPaperSize: attrs.add xlsxAttr("paperSize", $ps.paperSize)
    if ps.paperWidth != "": attrs.add xlsxAttr("paperWidth", ps.paperWidth)
    if ps.scale != 0: attrs.add xlsxAttr("scale", $ps.scale)
    if ps.useFirstPageNumber:
      attrs.add xlsxAttr("useFirstPageNumber", "1")
    if ps.usePrinterDefaults:
      attrs.add xlsxAttr("usePrinterDefaults", "1")
    if ps.verticalDpi != "": attrs.add xlsxAttr("verticalDpi", ps.verticalDpi)
    e.emptyTag("pageSetup", attrs)
  if s.hasHeaderFooter:
    let hf = s.headerFooter
    var attrs = ""
    if hf.differentOddEven: attrs.add xlsxAttr("differentOddEven", "1")
    if hf.differentFirst: attrs.add xlsxAttr("differentFirst", "1")
    if hf.hasScaleWithDoc:
      attrs.add xlsxAttr("scaleWithDoc", if hf.scaleWithDoc: "1" else: "0")
    if hf.hasAlignWithMargins:
      attrs.add xlsxAttr("alignWithMargins",
        if hf.alignWithMargins: "1" else: "0")
    let hasText = hf.oddHeader != "" or hf.oddFooter != "" or
      hf.evenHeader != "" or hf.evenFooter != "" or
      hf.firstHeader != "" or hf.firstFooter != ""
    if not hasText:
      e.emptyTag("headerFooter", attrs)
    else:
      e.openTag("headerFooter", attrs)
      if hf.oddHeader != "": e.elemNode("oddHeader", hf.oddHeader)
      if hf.oddFooter != "": e.elemNode("oddFooter", hf.oddFooter)
      if hf.evenHeader != "": e.elemNode("evenHeader", hf.evenHeader)
      if hf.evenFooter != "": e.elemNode("evenFooter", hf.evenFooter)
      if hf.firstHeader != "": e.elemNode("firstHeader", hf.firstHeader)
      if hf.firstFooter != "": e.elemNode("firstFooter", hf.firstFooter)
      e.closeTag("headerFooter")
  if s.hasRowBreaks:
    e.writeBreaks("rowBreaks", s.rowBreaks)
  if s.hasColBreaks:
    e.writeBreaks("colBreaks", s.colBreaks)
  e.writePreserved(s, "customSheetProps")
  e.writePreserved(s, "cellWatches")
  if s.hasIgnoredErrors:
    if s.ignoredErrors.len == 0:
      e.emptyTag("ignoredErrors")
    else:
      e.openTag("ignoredErrors")
      for er in s.ignoredErrors:
        var eattrs = xlsxAttr("sqref", er.sqref)
        if er.evalError: eattrs.add xlsxAttr("evalError", "1")
        if er.twoDigitTextYear: eattrs.add xlsxAttr("twoDigitTextYear", "1")
        if er.numberStoredAsText:
          eattrs.add xlsxAttr("numberStoredAsText", "1")
        if er.formula: eattrs.add xlsxAttr("formula", "1")
        if er.formulaRange: eattrs.add xlsxAttr("formulaRange", "1")
        if er.unlockedFormula: eattrs.add xlsxAttr("unlockedFormula", "1")
        if er.emptyCellReference:
          eattrs.add xlsxAttr("emptyCellReference", "1")
        if er.listDataValidation:
          eattrs.add xlsxAttr("listDataValidation", "1")
        if er.calculatedColumn:
          eattrs.add xlsxAttr("calculatedColumn", "1")
        e.emptyTag("ignoredError", eattrs)
      e.closeTag("ignoredErrors")
  e.writePreserved(s, "smartTags")
  let drawRid = if s.pictures.len > 0 or s.charts.len > 0:
      let (dfound, _) = carriedDrawingPath(doc, s)
      if dfound: s.drawingRid else: sheetDrawingRelId(doc, s)
    else: s.drawingRid
  if drawRid != "":
    e.emptyTag("drawing", xlsxAttr("r:id", drawRid))
  let legacyRid = if s.comments.len > 0:
      let (vfound, _) = carriedSheetPartPath(doc, s, s.legacyDrawingRid)
      if vfound: s.legacyDrawingRid else: sheetLegacyRelId(doc, s)
    else: s.legacyDrawingRid
  if legacyRid != "":
    e.emptyTag("legacyDrawing", xlsxAttr("r:id", legacyRid))
  if s.legacyDrawingHfRid != "":
    e.emptyTag("legacyDrawingHF", xlsxAttr("r:id", s.legacyDrawingHfRid))
  e.writePreserved(s, "drawingHF")
  if s.pictureRid != "":
    e.emptyTag("picture", xlsxAttr("r:id", s.pictureRid))
  e.writePreserved(s, "oleObjects")
  e.writePreserved(s, "controls")
  e.writePreserved(s, "webPublishItems")
  e.writePreserved(s, "AlternateContent")
  let genTableIds = tableRelIds(doc, s)
  if s.hasTableParts or s.tables.len > 0:
    let allRids = s.tableParts & genTableIds
    var tattrs = ""
    if allRids.len > 0:
      tattrs.add xlsxAttr("count", $allRids.len)
    if allRids.len == 0:
      e.emptyTag("tableParts", tattrs)
    else:
      e.openTag("tableParts", tattrs)
      for rid in allRids:
        e.emptyTag("tablePart", xlsxAttr("r:id", rid))
      e.closeTag("tableParts")
  if s.sparklines.len > 0:
    e.addRaw(buildSparklineExtLst(s))
  else:
    e.writePreserved(s, "extLst")
  e.closeTag("worksheet")

proc writeSheetRelsXml(e: var XlsxEmit, doc: XlsxDoc,
    s: XlsxWSheet): bool =
  ## Sheet `.rels`: generated external-hyperlink entries (ids from
  ## `sheetHyperlinkIds`) plus surviving carried entries verbatim.
  ## Returns false (no part) when the sheet carries neither.
  var ext: seq[XlsxHyperlink] = @[]
  for h in s.hyperlinks:
    if h.target != "": ext.add h
  let kept = sheetKeptRels(doc, s)
  if ext.len == 0 and kept.len == 0 and s.tables.len == 0 and
      s.pictures.len == 0 and s.comments.len == 0 and
      s.threadedComments.len == 0 and s.pivots.len == 0 and
      s.charts.len == 0: return false
  e.decl()
  e.openTag("Relationships",
    xlsxAttr("xmlns",
      "http://schemas.openxmlformats.org/package/2006/relationships"))
  const relNs =
    "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
  let hIds = sheetHyperlinkIds(doc, s)
  for i, h in ext:
    e.emptyTag("Relationship",
      xlsxAttr("Id", hIds[i]) &
      xlsxAttr("Type", relNs & "/hyperlink") &
      xlsxAttr("Target", h.target) &
      xlsxAttr("TargetMode", "External"))
  let tIds = tableRelIds(doc, s)
  for i, t in s.tables:
    e.emptyTag("Relationship",
      xlsxAttr("Id", tIds[i]) &
      xlsxAttr("Type", relNs & "/table") &
      xlsxAttr("Target", "../tables/table" & $t.partNum & ".xml"))
  let pIds = pivotRelIds(doc, s)
  for i, p in s.pivots:
    e.emptyTag("Relationship",
      xlsxAttr("Id", pIds[i]) &
      xlsxAttr("Type", relNs & "/pivotTable") &
      xlsxAttr("Target", "../pivotTables/pivotTable" & $p.tableNum & ".xml"))
  if s.pictures.len > 0 or s.charts.len > 0:
    let (dfound, _) = carriedDrawingPath(doc, s)
    if not dfound:
      let dnum = drawingNums(doc).getOrDefault(s.name, 1)
      e.emptyTag("Relationship",
        xlsxAttr("Id", sheetDrawingRelId(doc, s)) &
        xlsxAttr("Type", relNs & "/drawing") &
        xlsxAttr("Target", "../drawings/drawing" & $dnum & ".xml"))
  if s.comments.len > 0:
    let (_, cfound, _) = carriedCommentsPart(doc, s)
    if not cfound:
      let cnum = commentsNums(doc).getOrDefault(s.name, 1)
      e.emptyTag("Relationship",
        xlsxAttr("Id", sheetCommentsRelId(doc, s)) &
        xlsxAttr("Type", relNs & "/comments") &
        xlsxAttr("Target", "../comments/comment" & $cnum & ".xml"))
    let (vfound, _) = carriedSheetPartPath(doc, s, s.legacyDrawingRid)
    if not vfound:
      let vnum = vmlNums(doc).getOrDefault(s.name, 1)
      e.emptyTag("Relationship",
        xlsxAttr("Id", sheetLegacyRelId(doc, s)) &
        xlsxAttr("Type", relNs & "/vmlDrawing") &
        xlsxAttr("Target", "../drawings/vmlDrawing" & $vnum & ".vml"))
  if s.threadedComments.len > 0:
    let (_, tfound, _) = carriedThreadedPart(doc, s)
    if not tfound:
      let tnum = threadedNums(doc).getOrDefault(s.name, 1)
      e.emptyTag("Relationship",
        xlsxAttr("Id", sheetThreadedRelId(doc, s)) &
        xlsxAttr("Type",
          "http://schemas.microsoft.com/office/2017/10/relationships/threadedComment") &
        xlsxAttr("Target",
          "../threadedComments/threadedComment" & $tnum & ".xml"))
  for entry in kept:
    var attrs = xlsxAttr("Id", entry.id) &
      xlsxAttr("Type", entry.relType) &
      xlsxAttr("Target", entry.target)
    if entry.targetMode != "":
      attrs.add xlsxAttr("TargetMode", entry.targetMode)
    e.emptyTag("Relationship", attrs)
  e.closeTag("Relationships")
  true

proc writeRichTextElem(e: var XlsxEmit, text: string) =
  ## One `<t>` element with preserve handling (SST plain + runs).
  if needsPreserve(text):
    e.openTag("t", xlsxAttr("xml:space", "preserve"))
  else:
    e.openTag("t")
  e.textNode(text)
  e.closeTag("t")

proc writeRichRunFont(e: var XlsxEmit, ft: XlsxFont) =
  ## One `rPr` element in CT_RPr child order (reader `parseRPr`
  ## inverse). Color prefers the raw spec (theme/indexed lossless).
  e.openTag("rPr")
  if ft.name != "": e.emptyTag("rFont", xlsxAttr("val", ft.name))
  if ft.hasCharset: e.emptyTag("charset", xlsxAttr("val", $ft.charset))
  if ft.hasFamily: e.emptyTag("family", xlsxAttr("val", $ft.family))
  if ft.bold: e.emptyTag("b")
  if ft.italic: e.emptyTag("i")
  if ft.strike: e.emptyTag("strike")
  if ft.outline: e.emptyTag("outline")
  if ft.shadow: e.emptyTag("shadow")
  if ft.condense: e.emptyTag("condense")
  if ft.extend: e.emptyTag("extend")
  discard e.writeColorElem("color", ft.colorSpec, ft.color)
  if ft.size != 0.0: e.emptyTag("sz", xlsxAttr("val", $ft.size))
  if ft.underline != "":
    if ft.underline == "single": e.emptyTag("u")
    else: e.emptyTag("u", xlsxAttr("val", ft.underline))
  if ft.vertAlign != "":
    e.emptyTag("vertAlign", xlsxAttr("val", ft.vertAlign))
  if ft.scheme != "": e.emptyTag("scheme", xlsxAttr("val", ft.scheme))
  e.closeTag("rPr")

proc writeSharedStringsXml(e: var XlsxEmit, doc: XlsxDoc) =
  e.decl()
  e.openTag("sst",
    xlsxAttr("xmlns",
      "http://schemas.openxmlformats.org/spreadsheetml/2006/main") &
    xlsxAttr("count", $doc.sstTotal) &
    xlsxAttr("uniqueCount", $doc.sst.len))
  for idx, s in doc.sst:
    e.openTag("si")
    let runs = doc.sstRuns.getOrDefault(idx)
    if runs.len == 0 or isPlainRuns(runs):
      e.writeRichTextElem(s)
    else:
      for run in runs:
        if run.hasFont:
          e.openTag("r")
          e.writeRichRunFont(run.font)
          e.writeRichTextElem(run.text)
          e.closeTag("r")
        else:
          e.writeRichTextElem(run.text)
    e.closeTag("si")
  e.closeTag("sst")

proc writeColorElem(e: var XlsxEmit, tag: string, spec: XlsxColorSpec,
    fallback: Color): bool =
  ## Emit one color element: raw spec when present, else the resolved
  ## fallback as rgb. Returns false when neither exists (caller omits
  ## or writes an empty element). Unknown kinds fail loudly.
  if spec.kind != "":
    case spec.kind
    of "rgb":
      e.emptyTag(tag, xlsxAttr("rgb", spec.rgb))
    of "theme":
      var attrs = xlsxAttr("theme", $spec.theme)
      if spec.tint != 0.0: attrs.add xlsxAttr("tint", $spec.tint)
      e.emptyTag(tag, attrs)
    of "indexed":
      e.emptyTag(tag, xlsxAttr("indexed", $spec.indexed))
    of "auto":
      e.emptyTag(tag, xlsxAttr("auto", "1"))
    else:
      raise newException(XlsxError, "unknown color kind: " & spec.kind)
    return true
  if fallback.valid:
    e.emptyTag(tag, xlsxAttr("rgb", colorToHex(fallback)))
    return true
  false

proc writeStyleFont(e: var XlsxEmit, ft: XlsxFont, isDefault: bool) =
  ## One `fonts/font` element (reader `parseStyleFont` inverse). The
  ## seeded default (index 0) keeps the blank-template `<color theme="1"/>`;
  ## added fonts emit `rgb` when the resolved color is valid.
  e.openTag("font")
  if ft.size != 0.0: e.emptyTag("sz", xlsxAttr("val", $ft.size))
  if isDefault:
    e.emptyTag("color", xlsxAttr("theme", "1"))
  else:
    discard e.writeColorElem("color", ft.colorSpec, ft.color)
  if ft.name != "": e.emptyTag("name", xlsxAttr("val", ft.name))
  if ft.hasCharset:
    e.emptyTag("charset", xlsxAttr("val", $ft.charset))
  if ft.hasFamily:
    e.emptyTag("family", xlsxAttr("val", $ft.family))
  if ft.bold: e.emptyTag("b")
  if ft.italic: e.emptyTag("i")
  if ft.strike: e.emptyTag("strike")
  if ft.outline: e.emptyTag("outline")
  if ft.shadow: e.emptyTag("shadow")
  if ft.condense: e.emptyTag("condense")
  if ft.extend: e.emptyTag("extend")
  if ft.underline != "":
    if ft.underline == "single": e.emptyTag("u")
    else: e.emptyTag("u", xlsxAttr("val", ft.underline))
  if ft.vertAlign != "":
    e.emptyTag("vertAlign", xlsxAttr("val", ft.vertAlign))
  if ft.scheme != "":
    e.emptyTag("scheme", xlsxAttr("val", ft.scheme))
  e.closeTag("font")

proc writeStyleFill(e: var XlsxEmit, fl: XlsxFill) =
  ## One `fills/fill` element (reader `parseStyleFill` inverse).
  ## Gradients emit from the shading variant geometry plus stop
  ## colors (positions 0/1, plus 0.5 for 3-stop variants); unmatched
  ## variants fail loudly here as a defensive check (`addStyle`
  ## rejects gradient authoring, open-edit rejects unmatched fills
  ## at hydrate time).
  e.openTag("fill")
  if fl.kind == "gradient":
    if fl.gradientStops.len > 0:
      var gattrs = ""
      if fl.gradientDegree != 0.0:
        gattrs.add xlsxAttr("degree", $fl.gradientDegree)
      if fl.gradientType != "":
        gattrs.add xlsxAttr("type", fl.gradientType)
      if fl.gradientLeft != 0.0:
        gattrs.add xlsxAttr("left", $fl.gradientLeft)
      if fl.gradientRight != 0.0:
        gattrs.add xlsxAttr("right", $fl.gradientRight)
      if fl.gradientTop != 0.0:
        gattrs.add xlsxAttr("top", $fl.gradientTop)
      if fl.gradientBottom != 0.0:
        gattrs.add xlsxAttr("bottom", $fl.gradientBottom)
      e.openTag("gradientFill", gattrs)
      for stop in fl.gradientStops:
        e.openTag("stop", xlsxAttr("position", $stop.position))
        if not e.writeColorElem("color", stop.spec, stop.color):
          e.emptyTag("color")
        e.closeTag("stop")
      e.closeTag("gradientFill")
      e.closeTag("fill")
      return
    if fl.shading < 0 or fl.shading >= GradientVariants.len:
      raise newException(XlsxError,
        "unsupported gradient fill: unmatched shading variant")
    let v = GradientVariants[fl.shading]
    var attrs = ""
    if v[0] != 0.0: attrs.add xlsxAttr("degree", $v[0])
    if v[5] != "": attrs.add xlsxAttr("type", v[5])
    if v[1] != 0.0: attrs.add xlsxAttr("left", $v[1])
    if v[2] != 0.0: attrs.add xlsxAttr("right", $v[2])
    if v[3] != 0.0: attrs.add xlsxAttr("top", $v[3])
    if v[4] != 0.0: attrs.add xlsxAttr("bottom", $v[4])
    e.openTag("gradientFill", attrs)
    for i, col in fl.gradientColors:
      let pos = if v[6] == 3:
        (if i == 0: 0.0 elif i == 1: 0.5 else: 1.0)
      else:
        (if i == 0: 0.0 else: 1.0)
      e.openTag("stop", xlsxAttr("position", $pos))
      if col.valid:
        e.emptyTag("color", xlsxAttr("rgb", colorToHex(col)))
      else:
        e.emptyTag("color")
      e.closeTag("stop")
    e.closeTag("gradientFill")
    e.closeTag("fill")
    return
  var attrs = xlsxAttr("patternType",
    if fl.pattern != "": fl.pattern else: "none")
  e.openTag("patternFill", attrs)
  discard e.writeColorElem("fgColor", fl.fgSpec, fl.fgColor)
  discard e.writeColorElem("bgColor", fl.bgSpec, fl.bgColor)
  e.closeTag("patternFill")
  e.closeTag("fill")

proc writeBorderSide(e: var XlsxEmit, tag: string, s: XlsxBorderSide) =
  if s.style == "":
    e.emptyTag(tag)
    return
  e.openTag(tag, xlsxAttr("style", s.style))
  discard e.writeColorElem("color", s.colorSpec, s.color)
  e.closeTag(tag)

proc writeStyleBorder(e: var XlsxEmit, b: XlsxBorder) =
  ## One `borders/border` element (reader `parseStyleBorder` inverse).
  var attrs = ""
  if b.diagonalUp: attrs.add xlsxAttr("diagonalUp", "1")
  if b.diagonalDown: attrs.add xlsxAttr("diagonalDown", "1")
  if b.outline: attrs.add xlsxAttr("outline", "1")
  e.openTag("border", attrs)
  e.writeBorderSide("left", b.left)
  e.writeBorderSide("right", b.right)
  e.writeBorderSide("top", b.top)
  e.writeBorderSide("bottom", b.bottom)
  e.writeBorderSide("diagonal", b.diagonal)
  e.writeBorderSide("vertical", b.vertical)
  e.writeBorderSide("horizontal", b.horizontal)
  e.closeTag("border")

proc writeXfAlignment(e: var XlsxEmit, a: XlsxAlignment) =
  var attrs = ""
  if a.horizontal != "": attrs.add xlsxAttr("horizontal", a.horizontal)
  if a.vertical != "": attrs.add xlsxAttr("vertical", a.vertical)
  if a.wrapText: attrs.add xlsxAttr("wrapText", "1")
  if a.shrinkToFit: attrs.add xlsxAttr("shrinkToFit", "1")
  if a.justifyLastLine: attrs.add xlsxAttr("justifyLastLine", "1")
  if a.indent != 0: attrs.add xlsxAttr("indent", $a.indent)
  if a.relativeIndent != 0:
    attrs.add xlsxAttr("relativeIndent", $a.relativeIndent)
  if a.readingOrder != 0:
    attrs.add xlsxAttr("readingOrder", $a.readingOrder)
  if a.textRotation != 0:
    attrs.add xlsxAttr("textRotation", $a.textRotation)
  e.emptyTag("alignment", attrs)

proc writeXfProtection(e: var XlsxEmit, p: XlsxProtection) =
  ## Both attrs always emit when a protection record exists: OOXML
  ## defaults `locked` to true, so omitting it would silently flip an
  ## explicitly unlocked cell back to locked on round-trip.
  let attrs = xlsxAttr("hidden", if p.hidden: "1" else: "0") &
    xlsxAttr("locked", if p.locked: "1" else: "0")
  e.emptyTag("protection", attrs)

proc writeXf(e: var XlsxEmit, xf: XlsxXf) =
  ## One `xf` element (`cellStyleXfs` and `cellXfs` share the shape).
  ## Negative ids omit their attribute (reader `optId` convention);
  ## emitting e.g. `xfId="-1"` would be invalid OOXML.
  var attrs = xlsxAttr("numFmtId", $xf.numFmtId)
  if xf.fontId >= 0: attrs.add xlsxAttr("fontId", $xf.fontId)
  if xf.fillId >= 0: attrs.add xlsxAttr("fillId", $xf.fillId)
  if xf.borderId >= 0: attrs.add xlsxAttr("borderId", $xf.borderId)
  if xf.xfId >= 0: attrs.add xlsxAttr("xfId", $xf.xfId)
  if xf.hasApplyNumberFormat:
    attrs.add xlsxAttr("applyNumberFormat",
      if xf.applyNumberFormat: "1" else: "0")
  if xf.hasApplyFont:
    attrs.add xlsxAttr("applyFont", if xf.applyFont: "1" else: "0")
  if xf.hasApplyFill:
    attrs.add xlsxAttr("applyFill", if xf.applyFill: "1" else: "0")
  if xf.hasApplyBorder:
    attrs.add xlsxAttr("applyBorder", if xf.applyBorder: "1" else: "0")
  if xf.hasApplyAlignment:
    attrs.add xlsxAttr("applyAlignment",
      if xf.applyAlignment: "1" else: "0")
  if xf.hasApplyProtection:
    attrs.add xlsxAttr("applyProtection",
      if xf.applyProtection: "1" else: "0")
  if xf.hasQuotePrefix:
    attrs.add xlsxAttr("quotePrefix",
      if xf.quotePrefix: "1" else: "0")
  if xf.hasPivotButton:
    attrs.add xlsxAttr("pivotButton",
      if xf.pivotButton: "1" else: "0")
  if xf.hasAlignment or xf.hasProtection:
    e.openTag("xf", attrs)
    if xf.hasAlignment: e.writeXfAlignment(xf.alignment)
    if xf.hasProtection: e.writeXfProtection(xf.protection)
    e.closeTag("xf")
  else:
    e.emptyTag("xf", attrs)

proc writeDxf(e: var XlsxEmit, dxf: XlsxDxf) =
  ## One `dxfs/dxf` element in excelize `xlsxDxf` child order:
  ## font, numFmt, fill, alignment, border, protection.
  e.openTag("dxf")
  if dxf.hasFont: e.writeStyleFont(dxf.font, false)
  if dxf.hasNumFmt:
    e.emptyTag("numFmt",
      xlsxAttr("numFmtId", $dxf.numFmtId) &
      xlsxAttr("formatCode", dxf.numFmtCode))
  if dxf.hasFill: e.writeStyleFill(dxf.fill)
  if dxf.hasAlignment: e.writeXfAlignment(dxf.alignment)
  if dxf.hasBorder: e.writeStyleBorder(dxf.border)
  if dxf.hasProtection: e.writeXfProtection(dxf.protection)
  e.closeTag("dxf")

proc writeStylesXml(e: var XlsxEmit, doc: XlsxDoc) =
  ## Stylesheet from the builder tables. Style-free saves emit exactly
  ## the W1 shape (seeded defaults only); added entries append past the
  ## seeds so default indices stay stable.
  e.decl()
  e.openTag("styleSheet",
    xlsxAttr("xmlns",
      "http://schemas.openxmlformats.org/spreadsheetml/2006/main"))
  if doc.styleNumFmtOrder.len > 0:
    e.openTag("numFmts", xlsxAttr("count", $doc.styleNumFmtOrder.len))
    for code in doc.styleNumFmtOrder:
      e.emptyTag("numFmt",
        xlsxAttr("numFmtId", $doc.styleNumFmtIds[code]) &
        xlsxAttr("formatCode", code))
    e.closeTag("numFmts")
  e.openTag("fonts", xlsxAttr("count", $doc.styleFonts.len))
  for i, ft in doc.styleFonts:
    e.writeStyleFont(ft, i == 0)
  e.closeTag("fonts")
  e.openTag("fills", xlsxAttr("count", $doc.styleFills.len))
  for fl in doc.styleFills:
    e.writeStyleFill(fl)
  e.closeTag("fills")
  e.openTag("borders", xlsxAttr("count", $doc.styleBorders.len))
  for b in doc.styleBorders:
    e.writeStyleBorder(b)
  e.closeTag("borders")
  let masters = if doc.styleCellStyleXfs.len > 0: doc.styleCellStyleXfs
    else: @[XlsxXf(numFmtId: 0, fontId: 0, fillId: 0, borderId: 0,
      xfId: -1)]
  e.openTag("cellStyleXfs", xlsxAttr("count", $masters.len))
  for xf in masters:
    e.writeXf(xf)
  e.closeTag("cellStyleXfs")
  e.openTag("cellXfs", xlsxAttr("count", $doc.styleXfs.len))
  for xf in doc.styleXfs:
    e.writeXf(xf)
  e.closeTag("cellXfs")
  let namedStyles = if doc.styleCellStyles.len > 0: doc.styleCellStyles
    else: @[XlsxNamedStyle(name: "Normal", xfId: 0, builtinId: 0,
      hasBuiltinId: true)]
  e.openTag("cellStyles", xlsxAttr("count", $namedStyles.len))
  for ns in namedStyles:
    var attrs = xlsxAttr("name", ns.name) & xlsxAttr("xfId", $ns.xfId)
    if ns.hasBuiltinId: attrs.add xlsxAttr("builtinId", $ns.builtinId)
    if ns.hasILevel: attrs.add xlsxAttr("iLevel", $ns.iLevel)
    if ns.hasHidden:
      attrs.add xlsxAttr("hidden", if ns.hidden: "1" else: "0")
    if ns.hasCustomBuiltin:
      attrs.add xlsxAttr("customBuiltin",
        if ns.customBuiltin: "1" else: "0")
    e.emptyTag("cellStyle", attrs)
  e.closeTag("cellStyles")
  if doc.styleDxfs.len > 0:
    e.openTag("dxfs", xlsxAttr("count", $doc.styleDxfs.len))
    for dxf in doc.styleDxfs:
      e.writeDxf(dxf)
    e.closeTag("dxfs")
  if doc.styleIndexedColors.len > 0:
    e.openTag("colors")
    e.openTag("indexedColors")
    for entry in doc.styleIndexedColors:
      e.emptyTag("rgbColor", xlsxAttr("rgb", entry))
    e.closeTag("indexedColors")
    e.closeTag("colors")
  e.closeTag("styleSheet")

proc writeThemeXml(e: var XlsxEmit) =
  ## Minimal DrawingML theme (same Office palette and minimal
  ## `fmtScheme`/`fontScheme` shape as the docx writer). The reader
  ## resolves all style colors through this part, so it ships on every
  ## save (style-free saves included) rather than conditionally.
  const palette = [
    ("dk1", "000000"), ("lt1", "FFFFFF"), ("dk2", "44546A"),
    ("lt2", "E7E6E6"), ("accent1", "4472C4"), ("accent2", "ED7D31"),
    ("accent3", "A5A5A5"), ("accent4", "FFC000"), ("accent5", "5B9BD5"),
    ("accent6", "70AD47"), ("hlink", "0563C1"), ("folHlink", "954F72")]
  e.decl()
  e.openTag("a:theme",
    xlsxAttr("xmlns:a",
      "http://schemas.openxmlformats.org/drawingml/2006/main") &
    xlsxAttr("name", "Office Theme"))
  e.openTag("a:themeElements")
  e.openTag("a:clrScheme", xlsxAttr("name", "Office"))
  for (slot, rgb) in palette:
    e.openTag("a:" & slot)
    e.emptyTag("a:srgbClr", xlsxAttr("val", rgb))
    e.closeTag("a:" & slot)
  e.closeTag("a:clrScheme")
  e.openTag("a:fmtScheme", xlsxAttr("name", "Office"))
  for lst in ["a:fillStyleLst", "a:lnStyleLst", "a:effectStyleLst",
      "a:bgFillStyleLst"]:
    e.openTag(lst)
    e.openTag("a:solidFill")
    e.emptyTag("a:schemeClr", xlsxAttr("val", "phClr"))
    e.closeTag("a:solidFill")
    e.closeTag(lst)
  e.closeTag("a:fmtScheme")
  e.openTag("a:fontScheme", xlsxAttr("name", "Office"))
  for kind in ["a:majorFont", "a:minorFont"]:
    e.openTag(kind)
    e.emptyTag("a:latin", xlsxAttr("typeface", "Calibri Light"))
    e.emptyTag("a:ea", xlsxAttr("typeface", ""))
    e.emptyTag("a:cs", xlsxAttr("typeface", ""))
    e.closeTag(kind)
  e.closeTag("a:fontScheme")
  e.closeTag("a:themeElements")
  e.closeTag("a:theme")

proc allocRelId(used: var Table[string, bool], counter: var int): string =
  ## Next free `rIdN` skipping ids reserved by carried entries.
  while true:
    let id = "rId" & $counter
    inc counter
    if not used.hasKey(id):
      used[id] = true
      return id

proc chartRelTarget(s: XlsxWSheet): string =
  ## Workbook-relative chartsheet target (`chartsheets/sheetN.xml`).
  if s.chartPart.startsWith("xl/"): s.chartPart[3 .. ^1]
  elif s.chartPart != "": s.chartPart
  else: "chartsheets/sheet" & $s.sheetId & ".xml"

proc chartFullPath(s: XlsxWSheet): string =
  ## Package-absolute chartsheet part path.
  if s.chartPart != "": s.chartPart
  else: "xl/chartsheets/sheet" & $s.sheetId & ".xml"

proc workbookRelPlan(doc: XlsxDoc): tuple[sheetIds: seq[string],
    entries: seq[XlsxRelEntry], pivotIds: seq[string]] =
  ## Generated workbook relationships plus surviving carried ones.
  ## Superseded carried entries (worksheets/styles/theme/SST that the
  ## writer regenerates) drop out; the rest keep their source ids so
  ## modeled references (pivotCaches, externalReferences) stay valid,
  ## and generated ids skip the reserved set.
  const relNs = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
  let carriedAll = doc.packageRels.getOrDefault("xl/workbook.xml")
  var sheetTargets = initTable[string, bool]()
  for s in doc.sheets:
    let genTarget = if s.isChartSheet: chartRelTarget(s)
      else: "worksheets/sheet" & $s.sheetId & ".xml"
    sheetTargets[joinPkgPath("xl/workbook.xml", genTarget)] = true
  var kept: seq[XlsxRelEntry] = @[]
  for entry in carriedAll:
    if entry.relType.endsWith("/worksheet") and
        sheetTargets.hasKey(joinPkgPath("xl/workbook.xml", entry.target)):
      continue
    if entry.relType.endsWith("/styles"): continue
    if entry.relType.endsWith("/theme"): continue
    if entry.relType.endsWith("/sharedStrings") and doc.sst.len > 0:
      continue
    kept.add entry
  var used = initTable[string, bool]()
  for entry in kept:
    used[entry.id] = true
  var counter = 1
  for s in doc.sheets:
    let id = allocRelId(used, counter)
    result.sheetIds.add id
    if s.isChartSheet:
      result.entries.add XlsxRelEntry(id: id,
        target: chartRelTarget(s), relType: relNs & "/chartsheet")
    else:
      result.entries.add XlsxRelEntry(id: id,
        target: "worksheets/sheet" & $s.sheetId & ".xml",
        relType: relNs & "/worksheet")
  result.entries.add XlsxRelEntry(id: allocRelId(used, counter),
    target: "styles.xml", relType: relNs & "/styles")
  result.entries.add XlsxRelEntry(id: allocRelId(used, counter),
    target: "theme/theme1.xml", relType: relNs & "/theme")
  if doc.sst.len > 0:
    result.entries.add XlsxRelEntry(id: allocRelId(used, counter),
      target: "sharedStrings.xml", relType: relNs & "/sharedStrings")
  if doc.persons.len > 0 and not hasCarriedPersonRel(doc):
    let ptarget = if doc.personsPart.startsWith("xl/"):
      doc.personsPart[3 .. ^1]
    elif doc.personsPart != "": doc.personsPart
    else: "persons/person.xml"
    result.entries.add XlsxRelEntry(id: allocRelId(used, counter),
      target: ptarget,
      relType: "http://schemas.microsoft.com/office/2017/10/relationships/person")
  for p in authoredPivots(doc):
    let pid = allocRelId(used, counter)
    result.pivotIds.add pid
    result.entries.add XlsxRelEntry(id: pid,
      target: "pivotCache/pivotCacheDefinition" & $p.defNum & ".xml",
      relType: relNs & "/pivotCacheDefinition")
  for entry in kept:
    result.entries.add entry

proc writePreservedWorkbook(e: var XlsxEmit, doc: XlsxDoc, slot: string) =
  ## Re-emit carried workbook inner-XML elements for one schema slot.
  for p in doc.preservedWorkbook:
    if p.tag == slot:
      e.addRaw(p.xml)

proc filteredCalcChain(doc: XlsxDoc): seq[XlsxCalcChainEntry] =
  ## Carried chain minus entries for removed sheets and cells edited
  ## through setters since open. Empty when the chain is dropped.
  if doc.calcChainDrop: return @[]
  var liveIds = initTable[int, bool]()
  for s in doc.sheets:
    liveIds[s.sheetId] = true
  for e in doc.calcChain:
    if not liveIds.hasKey(e.sheetId): continue
    var refNorm = e.`ref`
    try:
      let (c, r) = splitCellRef(e.`ref`)
      refNorm = joinCellName(c, r)
    except XlsxError:
      discard
    if doc.dirtyCells.hasKey($e.sheetId & "!" & refNorm): continue
    result.add e

proc writeWorkbookXml(e: var XlsxEmit, doc: XlsxDoc) =
  e.decl()
  var rootAttrs = xlsxAttr("xmlns",
      "http://schemas.openxmlformats.org/spreadsheetml/2006/main") &
    xlsxAttr("xmlns:r",
      "http://schemas.openxmlformats.org/officeDocument/2006/relationships")
  if doc.conformance != "":
    rootAttrs.add xlsxAttr("conformance", doc.conformance)
  e.openTag("workbook", rootAttrs)
  var fvattrs = ""
  if doc.fileVersion.appName != "":
    fvattrs.add xlsxAttr("appName", doc.fileVersion.appName)
  if doc.fileVersion.codeName != "":
    fvattrs.add xlsxAttr("codeName", doc.fileVersion.codeName)
  if doc.fileVersion.lastEdited != "":
    fvattrs.add xlsxAttr("lastEdited", doc.fileVersion.lastEdited)
  if doc.fileVersion.lowestEdited != "":
    fvattrs.add xlsxAttr("lowestEdited", doc.fileVersion.lowestEdited)
  if doc.fileVersion.rupBuild != "":
    fvattrs.add xlsxAttr("rupBuild", doc.fileVersion.rupBuild)
  e.emptyTag("fileVersion", fvattrs)
  e.writePreservedWorkbook(doc, "fileSharing")
  var wpattrs = ""
  if doc.date1904: wpattrs.add xlsxAttr("date1904", "1")
  if doc.workbookPr.showObjects != "":
    wpattrs.add xlsxAttr("showObjects", doc.workbookPr.showObjects)
  if doc.workbookPr.hasShowBorderUnselectedTables:
    wpattrs.add xlsxAttr("showBorderUnselectedTables",
      if doc.workbookPr.showBorderUnselectedTables: "1" else: "0")
  if doc.workbookPr.filterPrivacy:
    wpattrs.add xlsxAttr("filterPrivacy", "1")
  if doc.workbookPr.promptedSolutions:
    wpattrs.add xlsxAttr("promptedSolutions", "1")
  if doc.workbookPr.hasShowInkAnnotation:
    wpattrs.add xlsxAttr("showInkAnnotation",
      if doc.workbookPr.showInkAnnotation: "1" else: "0")
  if doc.workbookPr.backupFile: wpattrs.add xlsxAttr("backupFile", "1")
  if doc.workbookPr.hasSaveExternalLinkValues:
    wpattrs.add xlsxAttr("saveExternalLinkValues",
      if doc.workbookPr.saveExternalLinkValues: "1" else: "0")
  if doc.workbookPr.updateLinks != "":
    wpattrs.add xlsxAttr("updateLinks", doc.workbookPr.updateLinks)
  if doc.workbookPr.codeName != "":
    wpattrs.add xlsxAttr("codeName", doc.workbookPr.codeName)
  if doc.workbookPr.hidePivotFieldList:
    wpattrs.add xlsxAttr("hidePivotFieldList", "1")
  if doc.workbookPr.showPivotChartFilter:
    wpattrs.add xlsxAttr("showPivotChartFilter", "1")
  if doc.workbookPr.allowRefreshQuery:
    wpattrs.add xlsxAttr("allowRefreshQuery", "1")
  if doc.workbookPr.publishItems:
    wpattrs.add xlsxAttr("publishItems", "1")
  if doc.workbookPr.checkCompatibility:
    wpattrs.add xlsxAttr("checkCompatibility", "1")
  if doc.workbookPr.hasAutoCompressPictures:
    wpattrs.add xlsxAttr("autoCompressPictures",
      if doc.workbookPr.autoCompressPictures: "1" else: "0")
  if doc.workbookPr.refreshAllConnections:
    wpattrs.add xlsxAttr("refreshAllConnections", "1")
  if doc.workbookPr.defaultThemeVersion != "":
    wpattrs.add xlsxAttr("defaultThemeVersion",
      doc.workbookPr.defaultThemeVersion)
  e.emptyTag("workbookPr", wpattrs)
  e.writePreservedWorkbook(doc, "AlternateContent")
  if doc.hasWorkbookProtection:
    var protAttrs = ""
    if doc.workbookProtection.lockRevision:
      protAttrs.add xlsxAttr("lockRevision", "1")
    if doc.workbookProtection.lockStructure:
      protAttrs.add xlsxAttr("lockStructure", "1")
    if doc.workbookProtection.lockWindows:
      protAttrs.add xlsxAttr("lockWindows", "1")
    if doc.workbookProtection.revisionsAlgorithmName != "":
      protAttrs.add xlsxAttr("revisionsAlgorithmName",
        doc.workbookProtection.revisionsAlgorithmName)
    if doc.workbookProtection.revisionsHashValue != "":
      protAttrs.add xlsxAttr("revisionsHashValue",
        doc.workbookProtection.revisionsHashValue)
    if doc.workbookProtection.revisionsSaltValue != "":
      protAttrs.add xlsxAttr("revisionsSaltValue",
        doc.workbookProtection.revisionsSaltValue)
    if doc.workbookProtection.revisionsSpinCount != 0:
      protAttrs.add xlsxAttr("revisionsSpinCount",
        $doc.workbookProtection.revisionsSpinCount)
    if doc.workbookProtection.workbookAlgorithmName != "":
      protAttrs.add xlsxAttr("workbookAlgorithmName",
        doc.workbookProtection.workbookAlgorithmName)
    if doc.workbookProtection.workbookHashValue != "":
      protAttrs.add xlsxAttr("workbookHashValue",
        doc.workbookProtection.workbookHashValue)
    if doc.workbookProtection.workbookSaltValue != "":
      protAttrs.add xlsxAttr("workbookSaltValue",
        doc.workbookProtection.workbookSaltValue)
    if doc.workbookProtection.workbookSpinCount != 0:
      protAttrs.add xlsxAttr("workbookSpinCount",
        $doc.workbookProtection.workbookSpinCount)
    e.emptyTag("workbookProtection", protAttrs)
  e.openTag("bookViews")
  if doc.bookViews.len > 0:
    for v in doc.bookViews:
      var vattrs = ""
      if v.visibility != "": vattrs.add xlsxAttr("visibility", v.visibility)
      if v.minimized: vattrs.add xlsxAttr("minimized", "1")
      if v.hasShowHorizontalScroll:
        vattrs.add xlsxAttr("showHorizontalScroll",
          if v.showHorizontalScroll: "1" else: "0")
      if v.hasShowVerticalScroll:
        vattrs.add xlsxAttr("showVerticalScroll",
          if v.showVerticalScroll: "1" else: "0")
      if v.hasShowSheetTabs:
        vattrs.add xlsxAttr("showSheetTabs",
          if v.showSheetTabs: "1" else: "0")
      if v.xWindow != "": vattrs.add xlsxAttr("xWindow", v.xWindow)
      if v.yWindow != "": vattrs.add xlsxAttr("yWindow", v.yWindow)
      if v.hasWindowWidth:
        vattrs.add xlsxAttr("windowWidth", $v.windowWidth)
      if v.hasWindowHeight:
        vattrs.add xlsxAttr("windowHeight", $v.windowHeight)
      if v.hasTabRatio: vattrs.add xlsxAttr("tabRatio", $v.tabRatio)
      if v.hasFirstSheet:
        vattrs.add xlsxAttr("firstSheet", $v.firstSheet)
      if v.hasActiveTab: vattrs.add xlsxAttr("activeTab", $v.activeTab)
      if v.hasAutoFilterDateGrouping:
        vattrs.add xlsxAttr("autoFilterDateGrouping",
          if v.autoFilterDateGrouping: "1" else: "0")
      e.emptyTag("workbookView", vattrs)
  else:
    e.emptyTag("workbookView",
      xlsxAttr("xWindow", "0") & xlsxAttr("yWindow", "0") &
      xlsxAttr("windowWidth", "14805") & xlsxAttr("windowHeight", "8010"))
  e.closeTag("bookViews")
  e.openTag("sheets")
  let relPlan = workbookRelPlan(doc)
  for i, s in doc.sheets:
    var sattrs = xlsxAttr("name", s.name) &
      xlsxAttr("sheetId", $s.sheetId)
    if s.state != "": sattrs.add xlsxAttr("state", s.state)
    sattrs.add xlsxAttr("r:id", relPlan.sheetIds[i])
    e.emptyTag("sheet", sattrs)
  e.closeTag("sheets")
  if doc.hasFunctionGroups:
    var fgAttrs = ""
    if doc.functionGroupsCount != 0:
      fgAttrs.add xlsxAttr("builtInGroupCount", $doc.functionGroupsCount)
    if doc.functionGroups.len == 0:
      e.emptyTag("functionGroups", fgAttrs)
    else:
      e.openTag("functionGroups", fgAttrs)
      for g in doc.functionGroups:
        e.emptyTag("functionGroup", xlsxAttr("name", g.name))
      e.closeTag("functionGroups")
  if doc.hasExternalReferences:
    if doc.externalReferences.len == 0:
      e.emptyTag("externalReferences")
    else:
      e.openTag("externalReferences")
      for rid in doc.externalReferences:
        e.emptyTag("externalReference", xlsxAttr("r:id", rid))
      e.closeTag("externalReferences")
  if doc.definedNames.len > 0:
    e.openTag("definedNames")
    for dn in doc.definedNames:
      var attrs = xlsxAttr("name", dn.name)
      if dn.scope != "Workbook":
        # 0-based index into workbook order (reader parity).
        var localId = -1
        for i, s in doc.sheets:
          if s.name == dn.scope:
            localId = i
            break
        attrs.add xlsxAttr("localSheetId", $localId)
      if dn.hidden: attrs.add xlsxAttr("hidden", "1")
      if dn.comment != "": attrs.add xlsxAttr("comment", dn.comment)
      e.elemNode("definedName", dn.refersTo, attrs)
    e.closeTag("definedNames")
  var cattrs = ""
  if doc.calcPr.calcId != 0:
    cattrs.add xlsxAttr("calcId", $doc.calcPr.calcId)
  if doc.calcPr.calcMode != "":
    cattrs.add xlsxAttr("calcMode", doc.calcPr.calcMode)
  if doc.calcPr.fullCalcOnLoad or doc.calcChainDrop:
    cattrs.add xlsxAttr("fullCalcOnLoad", "1")
  if doc.calcPr.refMode != "": cattrs.add xlsxAttr("refMode", doc.calcPr.refMode)
  if doc.calcPr.iterate: cattrs.add xlsxAttr("iterate", "1")
  if doc.calcPr.iterateCount != 0:
    cattrs.add xlsxAttr("iterateCount", $doc.calcPr.iterateCount)
  if doc.calcPr.iterateDelta != 0.0:
    cattrs.add xlsxAttr("iterateDelta", $doc.calcPr.iterateDelta)
  if doc.calcPr.hasConcurrentCalc:
    cattrs.add xlsxAttr("concurrentCalc",
      if doc.calcPr.concurrentCalc: "1" else: "0")
  if doc.calcPr.concurrentManualCount != 0:
    cattrs.add xlsxAttr("concurrentManualCount",
      $doc.calcPr.concurrentManualCount)
  if doc.calcPr.forceFullCalc: cattrs.add xlsxAttr("forceFullCalc", "1")
  if doc.calcPr.calcCompleted: cattrs.add xlsxAttr("calcCompleted", "1")
  if doc.calcPr.calcOnSave: cattrs.add xlsxAttr("calcOnSave", "1")
  if doc.calcPr.fullPrecision: cattrs.add xlsxAttr("fullPrecision", "1")
  e.emptyTag("calcPr", cattrs)
  e.writePreservedWorkbook(doc, "oleSize")
  e.writePreservedWorkbook(doc, "customWorkbookViews")
  let authoredPivs = authoredPivots(doc)
  if doc.hasPivotCaches or authoredPivs.len > 0:
    if doc.pivotCaches.len == 0 and authoredPivs.len == 0:
      e.emptyTag("pivotCaches")
    else:
      e.openTag("pivotCaches")
      for pc in doc.pivotCaches:
        e.emptyTag("pivotCache",
          xlsxAttr("cacheId", $pc.cacheId) & xlsxAttr("r:id", pc.rid))
      for i, p in authoredPivs:
        e.emptyTag("pivotCache",
          xlsxAttr("cacheId", $p.cacheId) &
          xlsxAttr("r:id", relPlan.pivotIds[i]))
      e.closeTag("pivotCaches")
  e.writePreservedWorkbook(doc, "smartTagPr")
  e.writePreservedWorkbook(doc, "smartTagTypes")
  e.writePreservedWorkbook(doc, "webPublishing")
  if doc.hasFileRecoveryPr:
    var frAttrs = ""
    if doc.fileRecoveryPr.autoRecover:
      frAttrs.add xlsxAttr("autoRecover", "1")
    if doc.fileRecoveryPr.crashSave:
      frAttrs.add xlsxAttr("crashSave", "1")
    if doc.fileRecoveryPr.dataExtractLoad:
      frAttrs.add xlsxAttr("dataExtractLoad", "1")
    if doc.fileRecoveryPr.repairLoad:
      frAttrs.add xlsxAttr("repairLoad", "1")
    e.emptyTag("fileRecoveryPr", frAttrs)
  e.writePreservedWorkbook(doc, "webPublishObjects")
  e.writePreservedWorkbook(doc, "extLst")
  e.closeTag("workbook")

proc writeWorkbookRels(e: var XlsxEmit, doc: XlsxDoc) =
  ## Generated entries (ids from `workbookRelPlan`, skipping carried
  ## ids) followed by surviving carried entries verbatim.
  e.decl()
  e.openTag("Relationships",
    xlsxAttr("xmlns",
      "http://schemas.openxmlformats.org/package/2006/relationships"))
  let plan = workbookRelPlan(doc)
  for entry in plan.entries:
    var attrs = xlsxAttr("Id", entry.id) &
      xlsxAttr("Type", entry.relType) &
      xlsxAttr("Target", entry.target)
    if entry.targetMode != "":
      attrs.add xlsxAttr("TargetMode", entry.targetMode)
    e.emptyTag("Relationship", attrs)
  e.closeTag("Relationships")

proc writeRootRels(e: var XlsxEmit, doc: XlsxDoc) =
  ## Generated root rels plus surviving carried root entries (the
  ## three regenerated types drop out; colliding ids remap to
  ## `rIdC<n>` since nothing references root rel ids by name).
  e.decl()
  e.openTag("Relationships",
    xlsxAttr("xmlns",
      "http://schemas.openxmlformats.org/package/2006/relationships"))
  const pkgNs =
    "http://schemas.openxmlformats.org/package/2006/relationships"
  const docNs =
    "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
  e.emptyTag("Relationship",
    xlsxAttr("Id", "rId1") &
    xlsxAttr("Type", docNs & "/officeDocument") &
    xlsxAttr("Target", "xl/workbook.xml"))
  e.emptyTag("Relationship",
    xlsxAttr("Id", "rId2") &
    xlsxAttr("Type", pkgNs & "/metadata/core-properties") &
    xlsxAttr("Target", "docProps/core.xml"))
  e.emptyTag("Relationship",
    xlsxAttr("Id", "rId3") &
    xlsxAttr("Type", docNs & "/extended-properties") &
    xlsxAttr("Target", "docProps/app.xml"))
  var used = initTable[string, bool]()
  used["rId1"] = true
  used["rId2"] = true
  used["rId3"] = true
  var counter = 1
  for entry in doc.packageRels.getOrDefault(""):
    if entry.relType.endsWith("/officeDocument"): continue
    if entry.relType.endsWith("/core-properties"): continue
    if entry.relType.endsWith("/extended-properties"): continue
    var emitEntry = entry
    if used.hasKey(emitEntry.id):
      while true:
        let nid = "rIdC" & $counter
        inc counter
        if not used.hasKey(nid):
          emitEntry.id = nid
          break
    used[emitEntry.id] = true
    var attrs = xlsxAttr("Id", emitEntry.id) &
      xlsxAttr("Type", emitEntry.relType) &
      xlsxAttr("Target", emitEntry.target)
    if emitEntry.targetMode != "":
      attrs.add xlsxAttr("TargetMode", emitEntry.targetMode)
    e.emptyTag("Relationship", attrs)
  e.closeTag("Relationships")

proc writeContentTypes(e: var XlsxEmit, doc: XlsxDoc) =
  e.decl()
  e.openTag("Types",
    xlsxAttr("xmlns",
      "http://schemas.openxmlformats.org/package/2006/content-types"))
  e.emptyTag("Default",
    xlsxAttr("Extension", "rels") &
    xlsxAttr("ContentType",
      "http://schemas.openxmlformats.org/package/2006/relationships"))
  e.emptyTag("Default",
    xlsxAttr("Extension", "xml") &
    xlsxAttr("ContentType", "application/xml"))
  var defaultExts = initTable[string, bool]()
  defaultExts["rels"] = true
  defaultExts["xml"] = true
  for d in doc.contentDefaults:
    if d.extension == "" or defaultExts.hasKey(d.extension): continue
    defaultExts[d.extension] = true
    e.emptyTag("Default",
      xlsxAttr("Extension", d.extension) &
      xlsxAttr("ContentType", d.contentType))
  for m in doc.authoredMedia:
    if defaultExts.hasKey(m.ext): continue
    defaultExts[m.ext] = true
    e.emptyTag("Default",
      xlsxAttr("Extension", m.ext) &
      xlsxAttr("ContentType", picContentType(m.ext)))
  e.emptyTag("Override",
    xlsxAttr("PartName", "/xl/workbook.xml") &
    xlsxAttr("ContentType",
      "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"))
  for s in doc.sheets:
    if s.isChartSheet:
      e.emptyTag("Override",
        xlsxAttr("PartName", "/" & chartFullPath(s)) &
        xlsxAttr("ContentType",
          "application/vnd.openxmlformats-officedocument.spreadsheetml.chartsheet+xml"))
    else:
      e.emptyTag("Override",
        xlsxAttr("PartName", "/xl/worksheets/sheet" & $s.sheetId & ".xml") &
        xlsxAttr("ContentType",
          "application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"))
  let dNums = drawingNums(doc)
  for s in doc.sheets:
    if s.pictures.len == 0 or s.isChartSheet: continue
    let (dfound, _) = carriedDrawingPath(doc, s)
    if dfound: continue
    e.emptyTag("Override",
      xlsxAttr("PartName",
        "/xl/drawings/drawing" & $dNums.getOrDefault(s.name, 1) & ".xml") &
      xlsxAttr("ContentType",
        "application/vnd.openxmlformats-officedocument.drawing+xml"))
  let cNums = commentsNums(doc)
  let vNums = vmlNums(doc)
  for s in doc.sheets:
    if s.comments.len == 0 or s.isChartSheet: continue
    let (_, cfound, _) = carriedCommentsPart(doc, s)
    if not cfound:
      e.emptyTag("Override",
        xlsxAttr("PartName",
          "/xl/comments/comment" & $cNums.getOrDefault(s.name, 1) & ".xml") &
        xlsxAttr("ContentType",
          "application/vnd.openxmlformats-officedocument.spreadsheetml.comments+xml"))
    let (vfound, _) = carriedSheetPartPath(doc, s, s.legacyDrawingRid)
    if not vfound:
      e.emptyTag("Override",
        xlsxAttr("PartName",
          "/xl/drawings/vmlDrawing" & $vNums.getOrDefault(s.name, 1) & ".vml") &
        xlsxAttr("ContentType",
          "application/vnd.openxmlformats-officedocument.vmlDrawing"))
  let tcNums = threadedNums(doc)
  for s in doc.sheets:
    if s.threadedComments.len == 0 or s.isChartSheet: continue
    let (_, tfound, _) = carriedThreadedPart(doc, s)
    if tfound: continue
    e.emptyTag("Override",
      xlsxAttr("PartName",
        "/xl/threadedComments/threadedComment" &
        $tcNums.getOrDefault(s.name, 1) & ".xml") &
      xlsxAttr("ContentType",
        "application/vnd.ms-excel.threadedComment+xml"))
  if doc.persons.len > 0 and not hasCarriedPersonRel(doc):
    e.emptyTag("Override",
      xlsxAttr("PartName", "/" & personsFullPath(doc)) &
      xlsxAttr("ContentType", "application/vnd.ms-excel.person+xml"))
  for s in doc.sheets:
    for ch in s.charts:
      e.emptyTag("Override",
        xlsxAttr("PartName", "/xl/charts/chart" & $ch.chartNum & ".xml") &
        xlsxAttr("ContentType",
          "application/vnd.openxmlformats-officedocument.drawingml.chart+xml"))
  for s in doc.sheets:
    for p in s.pivots:
      e.emptyTag("Override",
        xlsxAttr("PartName",
          "/xl/pivotCache/pivotCacheDefinition" & $p.defNum & ".xml") &
        xlsxAttr("ContentType",
          "application/vnd.openxmlformats-officedocument.spreadsheetml.pivotCacheDefinition+xml"))
      e.emptyTag("Override",
        xlsxAttr("PartName",
          "/xl/pivotCache/pivotCacheRecords" & $p.defNum & ".xml") &
        xlsxAttr("ContentType",
          "application/vnd.openxmlformats-officedocument.spreadsheetml.pivotCacheRecords+xml"))
      e.emptyTag("Override",
        xlsxAttr("PartName",
          "/xl/pivotTables/pivotTable" & $p.tableNum & ".xml") &
        xlsxAttr("ContentType",
          "application/vnd.openxmlformats-officedocument.spreadsheetml.pivotTable+xml"))
  for s in doc.sheets:
    for t in s.tables:
      e.emptyTag("Override",
        xlsxAttr("PartName", "/xl/tables/table" & $t.partNum & ".xml") &
        xlsxAttr("ContentType",
          "application/vnd.openxmlformats-officedocument.spreadsheetml.table+xml"))
  e.emptyTag("Override",
    xlsxAttr("PartName", "/xl/styles.xml") &
    xlsxAttr("ContentType",
      "application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"))
  e.emptyTag("Override",
    xlsxAttr("PartName", "/xl/theme/theme1.xml") &
    xlsxAttr("ContentType",
      "application/vnd.openxmlformats-officedocument.theme+xml"))
  if doc.sst.len > 0:
    e.emptyTag("Override",
      xlsxAttr("PartName", "/xl/sharedStrings.xml") &
      xlsxAttr("ContentType",
        "application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"))
  if filteredCalcChain(doc).len > 0:
    e.emptyTag("Override",
      xlsxAttr("PartName", "/xl/calcChain.xml") &
      xlsxAttr("ContentType",
        "application/vnd.openxmlformats-officedocument.spreadsheetml.calcChain+xml"))
  e.emptyTag("Override",
    xlsxAttr("PartName", "/docProps/core.xml") &
    xlsxAttr("ContentType",
      "application/vnd.openxmlformats-package.core-properties+xml"))
  e.emptyTag("Override",
    xlsxAttr("PartName", "/docProps/app.xml") &
    xlsxAttr("ContentType",
      "application/vnd.openxmlformats-officedocument.extended-properties+xml"))
  if doc.customProps.len > 0 or doc.customPropsTyped.len > 0:
    e.emptyTag("Override",
      xlsxAttr("PartName", "/docProps/custom.xml") &
      xlsxAttr("ContentType",
        "application/vnd.openxmlformats-officedocument.custom-properties+xml"))
  var modeledParts = initTable[string, bool]()
  modeledParts["xl/workbook.xml"] = true
  for s in doc.sheets:
    if s.isChartSheet:
      modeledParts[chartFullPath(s)] = true
    else:
      modeledParts["xl/worksheets/sheet" & $s.sheetId & ".xml"] = true
    for t in s.tables:
      modeledParts["xl/tables/table" & $t.partNum & ".xml"] = true
    for ch in s.charts:
      modeledParts["xl/charts/chart" & $ch.chartNum & ".xml"] = true
    for p in s.pivots:
      modeledParts["xl/pivotCache/pivotCacheDefinition" &
        $p.defNum & ".xml"] = true
      modeledParts["xl/pivotCache/pivotCacheRecords" &
        $p.defNum & ".xml"] = true
      modeledParts["xl/pivotTables/pivotTable" & $p.tableNum & ".xml"] = true
    if s.pictures.len > 0 and not s.isChartSheet:
      let (dfound, _) = carriedDrawingPath(doc, s)
      if not dfound:
        modeledParts["xl/drawings/drawing" &
          $dNums.getOrDefault(s.name, 1) & ".xml"] = true
    if s.comments.len > 0 and not s.isChartSheet:
      let (_, cfound2, _) = carriedCommentsPart(doc, s)
      if not cfound2:
        modeledParts["xl/comments/comment" &
          $commentsNums(doc).getOrDefault(s.name, 1) & ".xml"] = true
      let (vfound2, _) = carriedSheetPartPath(doc, s, s.legacyDrawingRid)
      if not vfound2:
        modeledParts["xl/drawings/vmlDrawing" &
          $vmlNums(doc).getOrDefault(s.name, 1) & ".vml"] = true
  modeledParts["xl/styles.xml"] = true
  modeledParts["xl/theme/theme1.xml"] = true
  if doc.sst.len > 0:
    modeledParts["xl/sharedStrings.xml"] = true
  if filteredCalcChain(doc).len > 0:
    modeledParts["xl/calcChain.xml"] = true
  modeledParts["docProps/core.xml"] = true
  modeledParts["docProps/app.xml"] = true
  if doc.customProps.len > 0 or doc.customPropsTyped.len > 0:
    modeledParts["docProps/custom.xml"] = true
  if doc.persons.len > 0 and not hasCarriedPersonRel(doc):
    modeledParts[personsFullPath(doc)] = true
  for s in doc.sheets:
    if s.threadedComments.len == 0 or s.isChartSheet: continue
    let (_, tfound2, _) = carriedThreadedPart(doc, s)
    if not tfound2:
      modeledParts["xl/threadedComments/threadedComment" &
        $threadedNums(doc).getOrDefault(s.name, 1) & ".xml"] = true
  var carriedEmitted = initTable[string, bool]()
  for ov in doc.contentOverrides:
    let part = if ov.partName.startsWith("/"): ov.partName[1 .. ^1]
      else: ov.partName
    if modeledParts.hasKey(part): continue
    if carriedEmitted.hasKey(part): continue
    if not doc.rawParts.hasKey(part): continue
    let shownName = if ov.partName.startsWith("/"): ov.partName
      else: "/" & part
    e.emptyTag("Override",
      xlsxAttr("PartName", shownName) &
      xlsxAttr("ContentType", ov.contentType))
    carriedEmitted[part] = true
  for name in doc.rawParts.keys:
    if name == "[Content_Types].xml" or name == "_rels/.rels": continue
    if carriedEmitted.hasKey(name): continue
    if modeledParts.hasKey(name): continue
    if name.endsWith(".rels"): continue
    if name == "xl/workbook.xml" or name == "xl/styles.xml" or
        name == "xl/sharedStrings.xml" or name == "docProps/core.xml" or
        name == "docProps/app.xml" or name == "docProps/custom.xml":
      continue
    if name.startsWith("xl/worksheets/sheet"):
      var modeled = false
      for s in doc.sheets:
        if name == "xl/worksheets/sheet" & $s.sheetId & ".xml":
          modeled = true
          break
      if modeled: continue
    let dot = name.rfind('.')
    let ext = if dot >= 0: name[dot + 1 .. ^1].toLowerAscii() else: ""
    if ext == "xml":
      e.emptyTag("Override",
        xlsxAttr("PartName", "/" & name) &
        xlsxAttr("ContentType", "application/xml"))
    else:
      e.emptyTag("Override",
        xlsxAttr("PartName", "/" & name) &
        xlsxAttr("ContentType", "application/octet-stream"))
  e.closeTag("Types")

proc writeCoreXml(e: var XlsxEmit, doc: XlsxDoc) =
  e.decl()
  e.openTag("cp:coreProperties",
    xlsxAttr("xmlns:cp",
      "http://schemas.openxmlformats.org/package/2006/metadata/core-properties") &
    xlsxAttr("xmlns:dc", "http://purl.org/dc/elements/1.1/") &
    xlsxAttr("xmlns:dcterms", "http://purl.org/dc/terms/") &
    xlsxAttr("xmlns:xsi",
      "http://www.w3.org/2001/XMLSchema-instance"))
  let p = doc.coreProps
  if p.creator != "": e.elemNode("dc:creator", p.creator)
  if p.title != "": e.elemNode("dc:title", p.title)
  if p.subject != "": e.elemNode("dc:subject", p.subject)
  if p.keywords != "": e.elemNode("cp:keywords", p.keywords)
  if p.description != "": e.elemNode("dc:description", p.description)
  if p.category != "": e.elemNode("cp:category", p.category)
  if p.contentStatus != "": e.elemNode("cp:contentStatus", p.contentStatus)
  if p.lastModifiedBy != "":
    e.elemNode("cp:lastModifiedBy", p.lastModifiedBy)
  if p.identifier != "": e.elemNode("dc:identifier", p.identifier)
  if p.language != "": e.elemNode("dc:language", p.language)
  if p.version != "": e.elemNode("cp:version", p.version)
  if p.revision != "": e.elemNode("cp:revision", p.revision)
  if p.created != "":
    e.elemNode("dcterms:created", p.created,
      xlsxAttr("xsi:type", "dcterms:W3CDTF"))
  if p.modified != "":
    e.elemNode("dcterms:modified", p.modified,
      xlsxAttr("xsi:type", "dcterms:W3CDTF"))
  e.closeTag("cp:coreProperties")

proc writeAppXml(e: var XlsxEmit, doc: XlsxDoc) =
  e.decl()
  e.openTag("Properties",
    xlsxAttr("xmlns",
      "http://schemas.openxmlformats.org/officeDocument/2006/extended-properties") &
    xlsxAttr("xmlns:vt",
      "http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes"))
  if doc.hasAppProps:
    let ap = doc.appProps
    if ap.`template` != "": e.elemNode("Template", ap.`template`)
    if ap.manager != "": e.elemNode("Manager", ap.manager)
    let company = if ap.company != "": ap.company else: doc.appCompany
    if company != "": e.elemNode("Company", company)
    if ap.hasLinksUpToDate:
      e.elemNode("LinksUpToDate", if ap.linksUpToDate: "true" else: "false")
    if ap.hasDocSecurity:
      e.elemNode("DocSecurity", $ap.docSecurity)
    if ap.hasScaleCrop:
      e.elemNode("ScaleCrop", if ap.scaleCrop: "true" else: "false")
    e.openTag("HeadingPairs")
    e.openTag("vt:vector",
      xlsxAttr("size", "1") & xlsxAttr("baseType", "variant"))
    e.openTag("vt:variant")
    e.elemNode("vt:lpwstr", "Worksheets")
    e.closeTag("vt:variant")
    e.openTag("vt:variant")
    e.elemNode("vt:i4", $doc.sheets.len)
    e.closeTag("vt:variant")
    e.closeTag("vt:vector")
    e.closeTag("HeadingPairs")
    e.openTag("TitlesOfParts")
    e.openTag("vt:vector",
      xlsxAttr("size", $doc.sheets.len) & xlsxAttr("baseType", "lpwstr"))
    for s in doc.sheets:
      e.elemNode("vt:lpwstr", s.name)
    e.closeTag("vt:vector")
    e.closeTag("TitlesOfParts")
    e.elemNode("Application",
      if ap.application != "": ap.application else: "opendocs")
    if ap.appVersion != "": e.elemNode("AppVersion", ap.appVersion)
  else:
    e.elemNode("Application", "opendocs")
    if doc.appCompany != "": e.elemNode("Company", doc.appCompany)
  e.closeTag("Properties")

proc writeCustomXml(e: var XlsxEmit, doc: XlsxDoc) =
  ## Typed carried properties keep their `vt:*` type and pid; the
  ## string table overlays them by name (table wins as lpwstr) and
  ## appends new names sorted with fresh pids past the max carried pid.
  e.decl()
  e.openTag("Properties",
    xlsxAttr("xmlns",
      "http://schemas.openxmlformats.org/officeDocument/2006/custom-properties") &
    xlsxAttr("xmlns:vt",
      "http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes"))
  var rows: seq[XlsxCustomProp] = @[]
  var seen = initTable[string, bool]()
  var maxPid = 1
  for p in doc.customPropsTyped:
    var entry = p
    if entry.hasPid: maxPid = max(maxPid, entry.pid)
    if doc.customProps.hasKey(entry.name):
      # The string table only wins when the caller actually changed
      # the value; hydrate fills it with flattened typed text, which
      # must not downgrade typed props (i4/bool/...) to lpwstr.
      let tv = doc.customProps[entry.name]
      let typedFlat = if entry.vtType == "bool":
        (if entry.text.strip().toLowerAscii() in ["1", "true", "on", "yes"]:
          "true" else: "false")
      else: entry.text
      if tv != typedFlat:
        entry.vtType = "lpwstr"
        entry.text = tv
    rows.add entry
    seen[entry.name] = true
  var names: seq[string] = @[]
  for k in doc.customProps.keys:
    if not seen.hasKey(k): names.add k
  names.sort()
  var nextPid = max(2, maxPid + 1)
  for name in names:
    rows.add XlsxCustomProp(name: name, vtType: "lpwstr",
      text: doc.customProps[name], pid: nextPid, hasPid: true)
    inc nextPid
  var assignPid = max(2, maxPid + 1)
  for row in rows:
    var pid = row.pid
    if not row.hasPid:
      pid = assignPid
      inc assignPid
    let vt = if row.vtType != "": row.vtType else: "lpwstr"
    e.openTag("property",
      xlsxAttr("fmtid", "{D5CDD505-2E9C-101B-9397-08002B2CF9AE}") &
      xlsxAttr("pid", $pid) & xlsxAttr("name", row.name))
    e.elemNode("vt:" & vt, row.text)
    e.closeTag("property")
  e.closeTag("Properties")

# ------------------------------------------------------------- packaging

proc buildParts(doc: var XlsxDoc, e: var XlsxEmit):
    seq[tuple[name: string, data: seq[byte]]] =
  ## Render every modeled part through the shared buffalo emitter
  ## (`clear` per part, backing reused). Caller packs or spills.
  e.writeContentTypes(doc)
  result.add ("[Content_Types].xml", e.toBytes())
  e.clear()
  e.writeRootRels(doc)
  result.add ("_rels/.rels", e.toBytes())
  e.clear()
  e.writeWorkbookXml(doc)
  result.add ("xl/workbook.xml", e.toBytes())
  e.clear()
  e.writeWorkbookRels(doc)
  result.add ("xl/_rels/workbook.xml.rels", e.toBytes())
  e.clear()
  e.writeStylesXml(doc)
  result.add ("xl/styles.xml", e.toBytes())
  e.clear()
  if doc.themeRaw.len > 0:
    # Carried source theme (open-edit fidelity): byte-exact so
    # theme-indexed colors keep resolving against the original palette.
    result.add ("xl/theme/theme1.xml", doc.themeRaw)
  else:
    e.writeThemeXml()
    result.add ("xl/theme/theme1.xml", e.toBytes())
    e.clear()
  if doc.sst.len > 0:
    e.writeSharedStringsXml(doc)
    result.add ("xl/sharedStrings.xml", e.toBytes())
    e.clear()
  for si in 0 ..< doc.sheets.len:
    if doc.sheets[si].isChartSheet:
      let cs = doc.sheets[si]
      if cs.cells.len > 0 or cs.merges.len > 0 or cs.cols.len > 0 or
          cs.hyperlinks.len > 0 or cs.conditionalFormats.len > 0 or
          cs.dataValidations.len > 0:
        raise newException(XlsxError,
          "chartsheet carries no worksheet content: " & cs.name)
      continue # part rides verbatim via rawParts
    e.writeSheetXml(doc, si)
    result.add ("xl/worksheets/sheet" & $doc.sheets[si].sheetId & ".xml",
      e.toBytes())
    e.clear()
    if e.writeSheetRelsXml(doc, doc.sheets[si]):
      result.add (sheetRelsPath(
        "xl/worksheets/sheet" & $doc.sheets[si].sheetId & ".xml"),
        e.toBytes())
      e.clear()
  let chain = filteredCalcChain(doc)
  if chain.len > 0:
    e.decl()
    e.openTag("calcChain",
      xlsxAttr("xmlns",
        "http://schemas.openxmlformats.org/spreadsheetml/2006/main"))
    for en in chain:
      var attrs = xlsxAttr("r", en.`ref`)
      if en.sheetId != 0: attrs.add xlsxAttr("i", $en.sheetId)
      if en.l: attrs.add xlsxAttr("l", "1")
      if en.s: attrs.add xlsxAttr("s", "1")
      if en.t: attrs.add xlsxAttr("t", "1")
      if en.a: attrs.add xlsxAttr("a", "1")
      e.emptyTag("c", attrs)
    e.closeTag("calcChain")
    result.add ("xl/calcChain.xml", e.toBytes())
    e.clear()
  var skipDrawingOwners = initTable[string, bool]()
  for s in doc.sheets:
    for t in s.tables:
      e.writeTableXml(t)
      result.add ("xl/tables/table" & $t.partNum & ".xml", e.toBytes())
      e.clear()
  for m in doc.authoredMedia:
    result.add ("xl/media/image" & $m.num & "." & m.ext, m.bytes)
  for si3, s in doc.sheets:
    if s.pictures.len == 0 and s.charts.len == 0: continue
    if s.drawingRid != "":
      let (dfound, _) = carriedDrawingPath(doc, s)
      if not dfound:
        raise newException(XlsxError,
          "carried drawing part not found for sheet: " & s.name)
    let built = buildDrawingPart(doc, s)
    skipDrawingOwners[built.path] = true
    result.add (built.path, built.data)
    e.decl()
    e.openTag("Relationships",
      xlsxAttr("xmlns",
        "http://schemas.openxmlformats.org/package/2006/relationships"))
    for entry in built.rels:
      var attrs = xlsxAttr("Id", entry.id) &
        xlsxAttr("Type", entry.relType) &
        xlsxAttr("Target", entry.target)
      if entry.targetMode != "":
        attrs.add xlsxAttr("TargetMode", entry.targetMode)
      e.emptyTag("Relationship", attrs)
    e.closeTag("Relationships")
    let dslash = built.path.rfind('/')
    let drelsPath = built.path[0 .. dslash] & "_rels/" &
      built.path[dslash + 1 .. ^1] & ".rels"
    result.add (drelsPath, e.toBytes())
    e.clear()
    for ch in s.charts:
      result.add ("xl/charts/chart" & $ch.chartNum & ".xml",
        buildChartPart(doc, si3, ch))
  for s in doc.sheets:
    if s.comments.len == 0: continue
    let builtC = buildCommentsPart(doc, s)
    result.add (builtC.path, builtC.data)
    let builtV = buildVmlPart(doc, s)
    result.add (builtV.path, builtV.data)
  for s in doc.sheets:
    if s.threadedComments.len == 0: continue
    let builtT = buildThreadedPart(doc, s)
    result.add (builtT.path, builtT.data)
  if doc.persons.len > 0:
    let builtP = buildPersonsPart(doc)
    result.add (builtP.path, builtP.data)
  for si2, s in doc.sheets:
    for p in s.pivots:
      let parts = buildPivotParts(doc, si2, p)
      result.add (parts.defPath, parts.defData)
      e.decl()
      e.openTag("Relationships",
        xlsxAttr("xmlns",
          "http://schemas.openxmlformats.org/package/2006/relationships"))
      e.emptyTag("Relationship",
        xlsxAttr("Id", "rId1") &
        xlsxAttr("Type",
          "http://schemas.openxmlformats.org/officeDocument/2006/relationships/pivotCacheRecords") &
        xlsxAttr("Target", "pivotCacheRecords" & $p.defNum & ".xml"))
      e.closeTag("Relationships")
      result.add ("xl/pivotCache/_rels/pivotCacheDefinition" &
        $p.defNum & ".xml.rels", e.toBytes())
      e.clear()
      result.add (parts.recPath, parts.recData)
      result.add (parts.tablePath, parts.tableData)
  # Carried rels parts for owners the writer does not regenerate
  # (drawings, pivot tables, comments, ...): verbatim from the
  # package graph, keyed by owner part path.
  for owner, entries in doc.packageRels:
    if owner == "" or owner == "xl/workbook.xml": continue
    if entries.len == 0: continue
    var isSheetOwner = false
    for s in doc.sheets:
      if owner == "xl/worksheets/sheet" & $s.sheetId & ".xml":
        isSheetOwner = true
        break
    if isSheetOwner: continue
    if skipDrawingOwners.hasKey(owner): continue
    let slash = owner.rfind('/')
    let relsPath = if slash < 0: "_rels/" & owner & ".rels"
      else: owner[0 .. slash] & "_rels/" & owner[slash + 1 .. ^1] & ".rels"
    e.decl()
    e.openTag("Relationships",
      xlsxAttr("xmlns",
        "http://schemas.openxmlformats.org/package/2006/relationships"))
    for entry in entries:
      var attrs = xlsxAttr("Id", entry.id) &
        xlsxAttr("Type", entry.relType) &
        xlsxAttr("Target", entry.target)
      if entry.targetMode != "":
        attrs.add xlsxAttr("TargetMode", entry.targetMode)
      e.emptyTag("Relationship", attrs)
    e.closeTag("Relationships")
    result.add (relsPath, e.toBytes())
    e.clear()
  e.writeCoreXml(doc)
  result.add ("docProps/core.xml", e.toBytes())
  e.clear()
  e.writeAppXml(doc)
  result.add ("docProps/app.xml", e.toBytes())
  e.clear()
  if doc.customProps.len > 0 or doc.customPropsTyped.len > 0:
    e.writeCustomXml(doc)
    result.add ("docProps/custom.xml", e.toBytes())
    e.clear()

proc saveXlsxBytes*(doc: var XlsxDoc,
    opts = defaultXlsxWriteOpts()): seq[byte] =
  ## Serialize the workbook to a complete `.xlsx` package in memory.
  ## Parts larger than the spill threshold stage through a temp dir and
  ## are mmap-read (`std/memfiles` + `buffalo/memView`) one at a time at
  ## pack time, so peak memory is one large part, not all parts.
  var e = initXlsxEmit()
  let parts = buildParts(doc, e)
  var spillDir = ""
  var spilled: seq[tuple[name: string, path: string]] = @[]
  var live: seq[tuple[name: string, data: seq[byte]]] = @[]
  var spilledBytes = 0
  try:
    for (name, data) in parts:
      if opts.spillThresholdBytes > 0 and
          data.len > opts.spillThresholdBytes:
        if spillDir == "":
          let base = if opts.spillDir == "": getTempDir()
            else: opts.spillDir
          try:
            spillDir = createTempDir("opendocs_", "_xlsxwrite", base)
          except OSError as err:
            raise newException(XlsxError,
              "cannot create spill dir: " & err.msg)
        let cap = if opts.spillCapBytes > 0: opts.spillCapBytes
          else: DefaultXlsxWriteSpillCapBytes
        if spilledBytes + data.len > cap:
          raise newException(XlsxError,
            "write spill cap exceeded by: " & name)
        let path = spillDir / name.replace("/", "__") & ".part"
        try:
          var sf: File
          if not open(sf, path, fmWrite):
            raise newException(XlsxError, "cannot spill " & name)
          try:
            if data.len > 0 and writeBytes(sf, data, 0, data.len) != data.len:
              raise newException(XlsxError, "short spill write: " & name)
          finally:
            close(sf)
        except IOError as err:
          raise newException(XlsxError,
            "cannot spill " & name & ": " & err.msg)
        spilled.add (name, path)
        spilledBytes += data.len
      else:
        live.add (name, data)
    # Pack: live parts straight in; spilled parts mmap-read one at a
    # time (zero-copy view -> single owned copy for the zip input).
    var w = newZipWriter()
    var emitted: seq[string] = @[]
    for (name, data) in live:
      w.addFile(name, data)
      emitted.add name
    for (name, path) in spilled:
      var mf: MemFile
      try:
        mf = memfiles.open(path, fmRead)
      except OSError as err:
        raise newException(XlsxError,
          "cannot map spilled part " & name & ": " & err.msg)
      try:
        if mf.size == 0:
          w.addFile(name, newSeq[byte](0))
        else:
          # Zero-copy view over the mapping; the single copy below
          # feeds the zip input (flate takes `openArray`, the store
          # keeps the owned seq).
          var data = newSeq[byte](mf.size)
          copyMem(addr data[0], unsafeAddr memView(mf)[0], mf.size)
          w.addFile(name, data)
      finally:
        memfiles.close(mf)
      emitted.add name
    for name, data in doc.rawParts:
      if name in emitted: continue
      if name == "_rels/.rels": continue
      if name == "[Content_Types].xml": continue
      var superseded = false
      for ename in emitted:
        if name == ename & ".rels":
          superseded = true
          break
      if superseded: continue
      if name.endsWith(".rels"):
        let base = name[0 ..< name.len - 5]
        if base in emitted: continue
        # Sheet `.rels` live under `_rels/` next to the sheet, not at
        # `sheet.xml.rels`: drop stale ones for regenerated sheets so a
        # carried hyperlink map can never dangle.
        if name.startsWith("xl/worksheets/_rels/") and
            name.endsWith(".xml.rels"):
          let leaf = name["xl/worksheets/_rels/".len ..< name.len - 5]
          if "xl/worksheets/" & leaf in emitted: continue
      w.addFile(name, data)
    try:
      result = w.toBytes()
    except ZipError as err:
      raise newException(XlsxError, "cannot pack xlsx: " & err.msg)
  finally:
    if spillDir != "":
      try: removeDir(spillDir)
      except OSError: discard

proc saveXlsx*(doc: var XlsxDoc, path: string,
    opts = defaultXlsxWriteOpts()) =
  ## Serialize the workbook to a `.xlsx` file on disk.
  let img = saveXlsxBytes(doc, opts)
  var f: File
  if not open(f, path, fmWrite):
    raise newException(XlsxError, "cannot write file: " & path)
  defer: close(f)
  if img.len > 0 and writeBytes(f, img, 0, img.len) != img.len:
    raise newException(XlsxError, "short write: " & path)

# ------------------------------------------------------- W4: open-edit

proc hydrateCell(doc: var XlsxDoc, f: XlsxFile, sheet: string, c: Cell) =
  ## One reader cell into the builder. Plain values copy verbatim
  ## (numbers keep their stored text, no `formatCellFloat` pass);
  ## shared/inline strings keep rich runs when present (plain text
  ## otherwise); `t="d"` ISO dates normalize to serials (excelize
  ## `getCellDate` parity); shared formulas flatten to plain formulas
  ## with per-cell cached values (the anchor translation is already the
  ## computed text); array/dataTable formulas keep type/ref (and
  ## dataTable inputs) on the anchor cell; out-of-range style
  ## indices fail loudly.
  let r = joinCellName(c.col, c.row)
  if c.styleIdx < 0 or c.styleIdx >= doc.styleXfs.len:
    raise newException(XlsxError,
      "style index out of range in " & sheet & "!" & r & ": " &
      $c.styleIdx)
  let si = doc.sheetIdx[sheet.toLowerAscii()]
  template put(cell: XlsxWCell) =
    doc.sheets[si].cells[cellKey(c.col, c.row)] = cell
  if c.hasFormula:
    case c.formula.ftype
    of "", "shared":
      let text =
        if c.formula.ftype == "shared":
          # Anchors and members alike expand through the anchor
          # translation (members carry no text of their own); dangling
          # `si` values expand to "" (reader parity).
          try: f.getCellFormula(sheet, r)
          except XlsxError as err:
            raise newException(XlsxError,
              "cannot expand shared formula in " & sheet & "!" & r &
              ": " & err.msg)
        else:
          c.formula.content
      let cachedKind = case c.cellType
        of ctyFormula: "str"
        of ctyBool: "b"
        of ctyError: "e"
        else: ""
      put XlsxWCell(kind: wckFormula, styleIdx: c.styleIdx,
        formula: text, cachedVal: c.raw,
        cachedIsStr: cachedKind == "str", cachedKind: cachedKind)
    of "array", "dataTable":
      # Anchor-only in valid files: type/ref (and dataTable inputs)
      # ride on this cell; range members hydrate as plain values.
      let cachedKind = case c.cellType
        of ctyFormula: "str"
        of ctyBool: "b"
        of ctyError: "e"
        else: ""
      put XlsxWCell(kind: wckFormula, styleIdx: c.styleIdx,
        formula: c.formula.content, cachedVal: c.raw,
        cachedIsStr: cachedKind == "str", cachedKind: cachedKind,
        ftype: c.formula.ftype, `ref`: c.formula.`ref`,
        dt2d: c.formula.dt2d, dtr: c.formula.dtr,
        r1: c.formula.r1, r2: c.formula.r2)
    else:
      raise newException(XlsxError,
        "unsupported formula type in " & sheet & "!" & r & ": " &
        c.formula.ftype)
    return
  case c.cellType
  of ctySharedString:
    if c.raw == "":
      put XlsxWCell(kind: wckString, styleIdx: c.styleIdx, strVal: "")
    else:
      let idx =
        try: parseInt(c.raw)
        except ValueError:
          raise newException(XlsxError,
            "bad shared string index in " & sheet & "!" & r)
      let text =
        try: f.sharedString(idx)
        except XlsxError as err:
          raise newException(XlsxError,
            "cannot resolve string in " & sheet & "!" & r & ": " & err.msg)
      discard f.sharedStrings()
      let runs = if idx >= 0 and idx < f.sstNodes.len:
        richRunsOf(f, f.sstNodes[idx])
      else: @[]
      if runs.len == 0 or isPlainRuns(runs):
        let t = truncateUtf16(text, MaxCellChars)
        discard doc.internString(t)
        inc doc.sstTotal
        put XlsxWCell(kind: wckString, styleIdx: c.styleIdx, strVal: t)
      else:
        let norm = truncateRichRuns(runs)
        discard doc.internRich(norm)
        inc doc.sstTotal
        put XlsxWCell(kind: wckString, styleIdx: c.styleIdx,
          strVal: runsPlainText(norm), runs: norm)
  of ctyInlineString:
    let runs = richRunsOf(f, c.isNode)
    if runs.len == 0 or isPlainRuns(runs):
      let t = truncateUtf16(c.inlineText, MaxCellChars)
      discard doc.internString(t)
      inc doc.sstTotal
      put XlsxWCell(kind: wckString, styleIdx: c.styleIdx, strVal: t)
    else:
      let norm = truncateRichRuns(runs)
      discard doc.internRich(norm)
      inc doc.sstTotal
      put XlsxWCell(kind: wckString, styleIdx: c.styleIdx,
        strVal: runsPlainText(norm), runs: norm)
  of ctyBool:
    put XlsxWCell(kind: wckBool, styleIdx: c.styleIdx,
      boolVal: c.raw == "1")
  of ctyDate:
    let (ok, serial) = isoToSerial(c.raw)
    if not ok:
      raise newException(XlsxError,
        "bad ISO date in " & sheet & "!" & r & ": " & c.raw)
    put XlsxWCell(kind: wckDate, styleIdx: c.styleIdx,
      dateSerial: parseFloat(serial))
  of ctyError:
    put XlsxWCell(kind: wckError, styleIdx: c.styleIdx, errText: c.raw)
  else:
    put XlsxWCell(kind: wckNumber, styleIdx: c.styleIdx, numRaw: c.raw)

proc openXlsxForEditBytes*(data: seq[byte],
    opts: XlsxReadOpts = XlsxReadOpts()): XlsxDoc =
  ## Open an existing package into the owned builder model for
  ## modify-and-resave. Cells hydrate per `hydrateCell`; style tables
  ## copy verbatim (indices stay aligned); merges/cols/row geometry/
  ## hyperlinks/defined names/docProps copy over; the source theme (when
  ## present) carries byte-exact so theme-indexed colors survive.
  ## Unmodeled parts carry as `rawParts` except `xl/calcChain.xml`,
  ## which is modeled and filtered by edited cells at save (dropped
  ## with `fullCalcOnLoad` after structural edits). Chartsheets carry
  ## verbatim as flagged
  ## builder sheets (missing parts and other sheet kinds fail loudly).
  let f = openXlsxBytes(data, opts)
  try:
    result = XlsxDoc(date1904: f.date1904,
      sheetIdx: initTable[string, int](),
      sstIndex: initTable[string, int](),
    sstRuns: initTable[int, seq[XlsxRichRun]](),
      customProps: initTable[string, string](),
      styleNumFmtIds: initTable[string, int](),
      packageRels: initTable[string, seq[XlsxRelEntry]](),
    dirtyCells: initTable[string, bool](),
      rawParts: initTable[string, seq[byte]]())
    # Style tables verbatim (seed-compatible: file tables replace the
    # blank seeds wholesale, so indices align with hydrated cells).
    result.styleFonts = f.styles.fonts
    if result.styleFonts.len == 0:
      result.styleFonts.add XlsxFont(name: "Calibri", size: 11.0,
        family: 2, hasFamily: true)
    result.styleFills = f.styles.fills
    if result.styleFills.len == 0:
      result.styleFills.add XlsxFill(kind: "pattern", pattern: "none")
      result.styleFills.add XlsxFill(kind: "pattern", pattern: "gray125")
    result.styleBorders = f.styles.borders
    if result.styleBorders.len == 0:
      result.styleBorders.add XlsxBorder()
    result.styleDxfs = f.styles.dxfs
    result.styleIndexedColors = f.styles.indexedColors
    # Custom formats: builtin codes remap to their builtin id,
    # duplicate codes collapse to one id (xf records remapped below),
    # claimed ids stay stable when free, collisions allocate above max.
    var numFmtRemap = initTable[int, int]()
    var claimedIds = initTable[int, bool]()
    var sourceIds: seq[int] = @[]
    for id in f.styles.numFmts.keys: sourceIds.add id
    sourceIds.sort()
    for id in sourceIds:
      let code = f.styles.numFmts[id]
      let builtin = builtinNumFmtId(code)
      if builtin >= 0:
        numFmtRemap[id] = builtin
        continue
      if result.styleNumFmtIds.hasKey(code):
        numFmtRemap[id] = result.styleNumFmtIds[code]
        continue
      var assigned = id
      if assigned < 164 or claimedIds.hasKey(assigned):
        var maxId = 163
        for usedId in claimedIds.keys: maxId = max(maxId, usedId)
        assigned = maxId + 1
      claimedIds[assigned] = true
      result.styleNumFmtIds[code] = assigned
      result.styleNumFmtOrder.add code
      numFmtRemap[id] = assigned
    result.styleXfs = f.styles.cellXfs
    if result.styleXfs.len == 0:
      result.styleXfs.add XlsxXf(numFmtId: 0, fontId: 0, fillId: 0,
        borderId: 0, xfId: 0)
    for xf in result.styleXfs.mitems:
      if numFmtRemap.hasKey(xf.numFmtId):
        xf.numFmtId = numFmtRemap[xf.numFmtId]
    result.styleCellStyleXfs = f.styles.cellStyleXfs
    if result.styleCellStyleXfs.len == 0:
      result.styleCellStyleXfs.add XlsxXf(numFmtId: 0, fontId: 0,
        fillId: 0, borderId: 0, xfId: -1)
    result.styleCellStyles = f.styles.cellStyles
    if result.styleCellStyles.len == 0:
      result.styleCellStyles.add XlsxNamedStyle(name: "Normal", xfId: 0,
        builtinId: 0, hasBuiltinId: true)
    # Gradient fills emit only for known shading variants (the reader
    # keeps stop colors but not free geometry); reject early and
    # loudly here rather than failing halfway through a later save.
    for fl in result.styleFills:
      if fl.kind == "gradient" and (fl.shading < 0 or
          fl.shading >= GradientVariants.len):
        raise newException(XlsxError,
          "unsupported gradient fill in styles: unmatched shading variant")
    result.workbookPr = f.workbookPr
    result.fileVersion = f.fileVersion
    if not f.hasFileVersion:
      result.fileVersion = XlsxFileVersion(appName: "xl", lastEdited: "6",
        lowestEdited: "6", rupBuild: "14420")
    result.hasWorkbookProtection = f.hasWorkbookProtection
    result.workbookProtection = f.workbookProtection
    result.bookViews = f.bookViews
    result.calcPr = if f.hasCalcPr: f.calcPr else: XlsxCalcPr(calcId: 122211)
    result.calcChain = f.calcChain
    # Without a parseable source chain, saves drop it and force a
    # full recalculation on load (see writeWorkbookXml).
    result.calcChainDrop = not f.hasCalcChain
    result.conformance = f.conformance
    result.functionGroups = f.functionGroups
    result.functionGroupsCount = f.functionGroupsCount
    result.hasFunctionGroups = f.hasFunctionGroups
    result.externalReferences = f.externalReferences
    result.hasExternalReferences = f.hasExternalReferences
    result.pivotCaches = f.pivotCaches
    result.hasPivotCaches = f.hasPivotCaches
    result.fileRecoveryPr = f.fileRecoveryPr
    result.hasFileRecoveryPr = f.hasFileRecoveryPr
    result.preservedWorkbook = f.preservedWorkbook
    result.persons = f.getPersons()
    result.personsPart = personsPartPath(f)
    result.appProps = f.appProps
    result.hasAppProps = f.hasAppProps
    result.customPropsTyped = f.customPropsList
    result.contentDefaults = f.contentDefaults
    result.contentOverrides = f.contentOverrides
    let srcWbPath = workbookPath(f)
    var sheetPartRename = initTable[string, string]()
    for sname in f.sheetOrder:
      if f.sheetParts.hasKey(sname) and
          f.sheetKinds.getOrDefault(sname, "worksheet") == "worksheet":
        sheetPartRename[f.sheetParts[sname]] =
          "xl/worksheets/sheet" & $f.sheetIds.getOrDefault(sname) & ".xml"
    for owner, entries in f.rels:
      var key = owner
      if owner == srcWbPath:
        key = "xl/workbook.xml"
      elif sheetPartRename.hasKey(owner):
        key = sheetPartRename[owner]
      result.packageRels[key] = entries
    # Sheets (workbook order, ids preserved).
    for name in f.sheetOrder:
      let kind = f.sheetKinds.getOrDefault(name, "worksheet")
      if kind == "chartsheet":
        let cpart = f.sheetParts.getOrDefault(name)
        if cpart == "" or not f.hasPart(cpart):
          raise newException(XlsxError,
            "cannot edit chartsheet with missing part: " & name)
        result.sheets.add XlsxWSheet(name: name,
          sheetId: f.sheetIds.getOrDefault(name),
          state: f.sheetStates.getOrDefault(name),
          isChartSheet: true, chartPart: cpart,
          cells: initTable[int, XlsxWCell](),
          rowHeights: initTable[int, float](),
          rowHidden: initTable[int, bool](),
          rowStyleIdxs: initTable[int, int](),
          rowCustomFormat: initTable[int, bool](),
          rowProps: initTable[int, XlsxRowProps]())
        result.sheetIdx[name.toLowerAscii()] = result.sheets.high
        continue
      if kind != "worksheet" or not f.sheetParts.hasKey(name):
        raise newException(XlsxError,
          "cannot edit dangling or unsupported sheet: " & name)
      result.sheets.add XlsxWSheet(name: name,
        sheetId: f.sheetIds.getOrDefault(name),
        state: f.sheetStates.getOrDefault(name),
        cells: initTable[int, XlsxWCell](),
        rowHeights: initTable[int, float](),
        rowHidden: initTable[int, bool](),
        rowStyleIdxs: initTable[int, int](),
        rowCustomFormat: initTable[int, bool](),
        rowProps: initTable[int, XlsxRowProps]())
      result.sheetIdx[name.toLowerAscii()] = result.sheets.high
    for name in f.sheetOrder:
      if result.sheets[result.sheetIdx[name.toLowerAscii()]].isChartSheet:
        continue # chartsheet parts carry verbatim via rawParts
      let s = f.getSheet(name)
      for r in s.rows:
        if r.height != -1.0:
          result.sheets[result.sheetIdx[name.toLowerAscii()]].rowHeights[
            r.r] = r.height
        if r.hidden:
          result.sheets[result.sheetIdx[name.toLowerAscii()]].rowHidden[
            r.r] = true
        if r.styleIdx >= 0:
          result.sheets[result.sheetIdx[name.toLowerAscii()]].rowStyleIdxs[
            r.r] = r.styleIdx
        if r.customFormat:
          result.sheets[result.sheetIdx[name.toLowerAscii()]].rowCustomFormat[
            r.r] = true
        if r.spans != "" or r.customHeight or r.outlineLevel >= 0 or
            r.collapsed or r.thickTop or r.thickBot or r.ph:
          result.sheets[result.sheetIdx[name.toLowerAscii()]].rowProps[r.r] =
            XlsxRowProps(spans: r.spans, customHeight: r.customHeight,
              outlineLevel: (if r.outlineLevel >= 0: r.outlineLevel else: 0),
              hasOutlineLevel: r.outlineLevel >= 0,
              collapsed: r.collapsed, thickTop: r.thickTop,
              thickBot: r.thickBot, ph: r.ph)
      for c in s.cols:
        result.sheets[result.sheetIdx[name.toLowerAscii()]].cols.add c
      for m in s.merges:
        result.sheets[result.sheetIdx[name.toLowerAscii()]].merges.add m
      for h in s.hyperlinks:
        result.sheets[result.sheetIdx[name.toLowerAscii()]].hyperlinks.add h
      for b in s.conditionalFormats:
        result.sheets[result.sheetIdx[name.toLowerAscii()]].conditionalFormats.add b
      for dv in s.dataValidations:
        result.sheets[result.sheetIdx[name.toLowerAscii()]].dataValidations.add dv
      result.sheets[result.sheetIdx[name.toLowerAscii()]].pr = s.pr
      result.sheets[result.sheetIdx[name.toLowerAscii()]].hasPr = s.hasPr
      result.sheets[result.sheetIdx[name.toLowerAscii()]].views = s.views
      result.sheets[result.sheetIdx[name.toLowerAscii()]].formatPr =
        s.formatPr
      result.sheets[result.sheetIdx[name.toLowerAscii()]].printOptions =
        s.printOptions
      result.sheets[result.sheetIdx[name.toLowerAscii()]].hasPrintOptions =
        s.hasPrintOptions
      result.sheets[result.sheetIdx[name.toLowerAscii()]].pageMargins =
        s.pageMargins
      result.sheets[result.sheetIdx[name.toLowerAscii()]].hasPageMargins =
        s.hasPageMargins
      result.sheets[result.sheetIdx[name.toLowerAscii()]].pageSetup =
        s.pageSetup
      result.sheets[result.sheetIdx[name.toLowerAscii()]].hasPageSetup =
        s.hasPageSetup
      result.sheets[result.sheetIdx[name.toLowerAscii()]].headerFooter =
        s.headerFooter
      result.sheets[result.sheetIdx[name.toLowerAscii()]].hasHeaderFooter =
        s.hasHeaderFooter
      result.sheets[result.sheetIdx[name.toLowerAscii()]].rowBreaks =
        s.rowBreaks
      result.sheets[result.sheetIdx[name.toLowerAscii()]].hasRowBreaks =
        s.hasRowBreaks
      result.sheets[result.sheetIdx[name.toLowerAscii()]].colBreaks =
        s.colBreaks
      result.sheets[result.sheetIdx[name.toLowerAscii()]].hasColBreaks =
        s.hasColBreaks
      result.sheets[result.sheetIdx[name.toLowerAscii()]].autoFilter =
        s.autoFilter
      result.sheets[result.sheetIdx[name.toLowerAscii()]].hasAutoFilter =
        s.hasAutoFilter
      result.sheets[result.sheetIdx[name.toLowerAscii()]].sortState =
        s.sortState
      result.sheets[result.sheetIdx[name.toLowerAscii()]].hasSortState =
        s.hasSortState
      result.sheets[result.sheetIdx[name.toLowerAscii()]].sheetProtection =
        s.sheetProtection
      result.sheets[result.sheetIdx[name.toLowerAscii()]].hasSheetProtection =
        s.hasSheetProtection
      result.sheets[result.sheetIdx[name.toLowerAscii()]].phoneticPr =
        s.phoneticPr
      result.sheets[result.sheetIdx[name.toLowerAscii()]].hasPhoneticPr =
        s.hasPhoneticPr
      result.sheets[result.sheetIdx[name.toLowerAscii()]].ignoredErrors =
        s.ignoredErrors
      result.sheets[result.sheetIdx[name.toLowerAscii()]].hasIgnoredErrors =
        s.hasIgnoredErrors
      result.sheets[result.sheetIdx[name.toLowerAscii()]].drawingRid =
        s.drawingRid
      result.sheets[result.sheetIdx[name.toLowerAscii()]].legacyDrawingRid =
        s.legacyDrawingRid
      result.sheets[result.sheetIdx[name.toLowerAscii()]].legacyDrawingHfRid =
        s.legacyDrawingHfRid
      result.sheets[result.sheetIdx[name.toLowerAscii()]].pictureRid =
        s.pictureRid
      result.sheets[result.sheetIdx[name.toLowerAscii()]].tableParts =
        s.tableParts
      result.sheets[result.sheetIdx[name.toLowerAscii()]].hasTableParts =
        s.hasTableParts
      result.sheets[result.sheetIdx[name.toLowerAscii()]].preserved =
        s.preserved
      for row in s.rows:
        for c in row.cells:
          result.hydrateCell(f, name, c)
    result.definedNames = f.definedNames
    result.coreProps = f.getDocProps()
    let app = f.getAppProps()
    if app.hasKey("Company"): result.appCompany = app["Company"]
    result.customProps = f.getCustomProps()
    if f.hasPart("xl/theme/theme1.xml"):
      result.themeRaw = f.readBytesPart("xl/theme/theme1.xml")
    # Carry-through: every part not regenerated below rides verbatim,
    # except the calc chain (always stale after an edit boundary).
    let wbPath = workbookPath(f)
    let slash = wbPath.rfind('/')
    let wbRels =
      if slash < 0: "_rels/" & wbPath & ".rels"
      else: wbPath[0 .. slash] & "_rels/" & wbPath[slash + 1 .. ^1] &
        ".rels"
    var modeled = initTable[string, bool]()
    modeled["[Content_Types].xml"] = true
    modeled["_rels/.rels"] = true
    modeled[wbPath] = true
    modeled[wbRels] = true
    modeled["xl/styles.xml"] = true
    modeled["xl/theme/theme1.xml"] = true
    if result.sst.len > 0 or f.hasPart("xl/sharedStrings.xml"):
      modeled["xl/sharedStrings.xml"] = true
    modeled["docProps/core.xml"] = true
    modeled["docProps/app.xml"] = true
    modeled["docProps/custom.xml"] = true
    for sname in f.sheetOrder:
      # Chartsheet parts are not modeled: they carry verbatim via
      # rawParts (and their rels via packageRels regeneration).
      if f.sheetKinds.getOrDefault(sname, "worksheet") != "worksheet":
        continue
      modeled[f.sheetParts[sname]] = true
      modeled[sheetRelsPath(f.sheetParts[sname])] = true
    for e in f.archive.entries:
      if modeled.hasKey(e.name): continue
      if e.name == "xl/calcChain.xml": continue
      if e.name.endsWith(".rels"): continue # carried in packageRels
      result.rawParts[e.name] = f.readBytesPart(e.name)
  finally:
    f.closeXlsx()

proc openXlsxForEdit*(path: string,
    opts: XlsxReadOpts = XlsxReadOpts()): XlsxDoc =
  ## File-backed `openXlsxForEditBytes`. Portable temp rules apply to
  ## the read spill dir (see `XlsxReadOpts`).
  var fh: File
  if not open(fh, path, fmRead):
    raise newException(XlsxError, "cannot open file: " & path)
  defer: close(fh)
  let size = getFileSize(fh).int
  var data = newSeq[byte](size)
  if size > 0 and readBytes(fh, data, 0, size) != size:
    raise newException(XlsxError, "short read: " & path)
  openXlsxForEditBytes(data, opts)

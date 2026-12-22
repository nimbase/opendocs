# XLSX Writer

Implementation: `src/opendocs/xlsx/write.nim` (builder + package assembly),
emit helper in `src/opendocs/xlsx/emit.nim`. Entry is `opendocs/xlsx`
(builder API lives alongside the reader; same canonical home).

## Writing

```nim
import opendocs/xlsx

var doc = newXlsxDoc()
doc.setCellStr("Sheet1", "A1", "hello")
doc.setCellNum("Sheet1", "B1", 1.5)
doc.setCellInt("Sheet1", "C1", 42)
doc.setCellBool("Sheet1", "D1", true)
doc.setCellDate("Sheet1", "E1", dateTime(2026, mJan, 2, 12, 0, 0, 0, utc()))
doc.setCellFormulaValue("Sheet1", "F1", "A1+1", 43.5)
let bytes = doc.saveXlsxBytes()
doc.saveXlsx("out.xlsx")
```

- `newXlsxDoc(date1904 = false)` — fresh workbook with one sheet
  (`Sheet1`). Deterministic: no timestamps unless the caller sets
  `coreProps.created/modified`.
- `addSheet(doc, name)` — append a sheet. Blank/forbidden/overlong names
  and case-insensitive duplicates fail loudly (`XlsxError`). Sheet rules
  (31 UTF-16 units, no `: \ / ? * [ ]`, no leading/trailing `'`)
  mirror excelize `checkSheetName`; the duplicate case diverges
  (excelize returns the existing index, this builder fails).
- `setCellStr / setCellNum / setCellInt / setCellBool / setCellDate` —
  the five cell types. Strings SST-dedupe (truncated at 32767 UTF-16
  units); numbers use the 15-significant-digit `formatCellFloat` form
  (ints exact); dates store serials in the workbook date system.
- `setCellFormula(doc, sheet, ref, formula)` (no cached value),
  `setCellFormulaValue(..., cached: float)` (numeric `<v>`),
  `setCellFormulaStr(..., cached: string)` (string `<v>`, `t="str"`).
  Leading `=` is rejected (pass `SUM(A1)`, not `=SUM(A1)`).
- `saveXlsxBytes(doc, opts) / saveXlsx(doc, path, opts)` — full package
  assembly. Modeled parts regenerate; `rawParts` re-emit byte-exact
  except superseded (same name or per-part `.rels` for a regenerated
  part, including stale sheet `.rels` under `xl/worksheets/_rels/`);
  `_rels/.rels` and `[Content_Types].xml` always regenerate.
  `ZipError` surfaces as `XlsxError`.

## Sheet extras (W2)

- `addMerge(doc, sheet, ref)` — merged range (`A1:B2`, absolutes and
  reversed corners accepted). Invalid refs and overlaps with an earlier
  merge fail loudly (the reader tolerates overlaps file-order-first;
  the builder refuses to author ambiguity). Merges grow the emitted
  `dimension` even when their cells are empty.
- `setColWidth(doc, sheet, min, max, width)` / `setColHidden(...)` —
  column ranges appended in call order (overlaps read back last-wins,
  reader parity). Non-positive widths fail (hide instead).
- `setRowHeight(doc, sheet, row, height)` / `setRowHidden(...)` —
  per-row geometry; rows with props but no cells still emit an empty
  `<row>`. Non-positive heights fail.
- `addHyperlink(doc, sheet, ref, target, location, display, tooltip)` —
  cell or range ref. External targets serialize through the sheet's
  `.rels` (`TargetMode="External"`, `rIdH1...` minting); internal
  `location`-only jumps inline. Both-empty fails; dangling `r:id`s are
  never authored (reader tolerates, builder refuses).
- `addDefinedName(doc, name, refersTo, scope, hidden, comment)` —
  workbook names. Blank/overlong/cell-ref-like names and unknown scopes
  fail; one leading `=` on `refersTo` is stripped (reader normalization).
  Workbook scope emits no `localSheetId`; sheet scope emits the 0-based
  workbook-order index.

See `tests/t_xlsx_write.nim` (20/20: W1 cells plus merges, geometry,
hyperlinks incl. rels part, defined names with scopes).

## Pre-W3 behavior (deliberate)

- All cells write style `0` (single default xf). Unstyled bools read back
  raw (`"1"`/`"0"`, not `TRUE`/`FALSE`); date serials read back as
  numbers. Formatted views need cell styles (W3).
- No theme part (reader treats a missing theme as "no color").
- `sst/count` is the total string-cell reference count (spec-correct);
  excelize sets `count == uniqueCount`.
- Dates on/before the epoch fail loudly instead of degrading to
  strings (excelize stores RFC3339 in that case).
- Non-finite floats store as `Inf` / `-Inf` / `NaN` shared strings
  (Go `fmt.Sprint` form, excelize `SetCellFloat` parity).
- Zip entry timestamps come from `opendocs/zip` (`now()`), so two saves
  of one model differ byte-wise. Tests round-trip through the reader,
  never byte-compare (same policy as the DOCX writer).

## Zero-copy I/O (`emit.nim`, `std/memfiles` + `buffalo`)

- Emit builds every part in one reusable `PooledBuffer[byte]`
  (`initPool` once per save, `clear` per part). Stack scratch uses
  `StaticBuffer` in a `buffaloScope` at call sites.
- Parts larger than `XlsxWriteOpts.spillThresholdBytes` stage through a
  temp dir and are mmap-read (`memfiles.open(fmRead)` + `buffalo/memView`)
  one at a time at pack time: peak memory is one large part, not all
  parts. `spillCapBytes` bounds the total staged; `spillDir` overrides
  the temp parent (default system temp). Same portable-temp rules as the
  reader (no hardcoded `/tmp`).

## Styles (W3)

- `XlsxCellStyle(numFmtCode, hasFont/font, hasFill/fill, hasBorder/border,
  hasAlignment/alignment, hasProtection/protection)` — component types
  reuse the reader model (`XlsxFont`, `XlsxFill`, `XlsxBorder`,
  `XlsxAlignment`, `XlsxProtection`) so `getCellStyle` round-trips
  compare equal. Only pattern fills supported (gradients fail loudly
  in `addStyle`).
- `addStyle(doc, style): int` — intern, return the `cellXfs` index.
  Index 0 stays reserved for unstyled cells, so even an empty style
  yields a nonzero index (this is what flips bools to `TRUE`/`FALSE`).
  Components dedupe structurally (including against the seeded blank
  defaults); `cellXfs` records dedupe among appended entries only.
  Custom number formats allocate ids from 164 up, deduped by code;
  builtin codes (e.g. `mm-dd-yy` -> 14) map to their builtin ids.
- `setCellStyle(doc, sheet, ref, idx)` / `setRangeStyle(doc, sheet,
  fromRef, toRef, idx)` — assign to existing cells only; absent cells
  and out-of-range indices fail loudly (no phantom cells).
- Every save ships a minimal `xl/theme/theme1.xml` (Office palette,
  docx-writer shape): the reader resolves all style colors through the
  theme, so conditional emission would silently drop colors.
- `setCellDate` + a date `numFmtCode` renders serials as dates
  (`formatApplied` true); any nonzero style index renders bools as
  `TRUE`/`FALSE`. Style-free cells keep the exact W1 shape.

- `openXlsxForEditBytes(data, opts) / openXlsxForEdit(path, opts)` (W4)
  — hydrate an existing package into the builder for modify-and-resave:
  cells (numbers verbatim, strings resolved to plain text, `t="d"` ISO
  dates normalized to serials per excelize `getCellDate`, bools coerced
  on `1`, errors carried, shared formulas flattened to plain formulas
  with per-cell cached values, array/dataTable formulas kept on the
  anchor cell with type/ref),
  style tables verbatim (indices stay aligned), merges/cols/row
  geometry/hyperlinks/defined names/docProps carried, source theme
  carried byte-exact. `xl/calcChain.xml` is modeled and filtered by
  edited cells (W4k; stale caches
  must not survive an edit); chartsheets carry verbatim (W4a); sheet
  `state` is modeled (W3+ P2a).

## W3+ P0 fidelity fixes

- Gradient fills emit from the reader shading variant (geometry plus
  stop colors at positions 0/1, plus 0.5 for 3-stop variants), so
  open-edit saves no longer fail on gradient-filled files. Unmatched
  variants fail loudly at `openXlsxForEdit` time.
- `cellStyleXfs` masters and `cellStyles` named styles parse and carry
  through open-edit verbatim (reader: `styles.cellStyleXfs`,
  `styles.cellStyles`; builder fields `styleCellStyleXfs`,
  `styleCellStyles`). Fresh builds still seed the single Normal master.
- Border `diagonalUp`/`diagonalDown`/`outline`, column
  `outlineLevel`/`collapsed`, and explicit protection values
  (`locked="0"`/`hidden="0"`) emit instead of being dropped.
- Custom number formats on open-edit remap builtin-duplicate codes to
  their builtin ids and collapse duplicate codes; new allocations go
  above the max claimed id (no `164 + count` collisions).
- Formula cached kinds survive: `setCellFormulaBool` (`t="b"`) and
  `setCellFormulaError` (`t="e"`) join `setCellFormulaStr`, and hydration
  preserves the source `t` for str/bool/error cached values.

## W3+ P1 styles depth

- Raw color specs (`XlsxColorSpec` beside the resolved `Color` on
  fonts, fills, border sides, gradient stops): author with
  `rgbColorSpec(hex)`, `themeColorSpec(idx, tint)`,
  `indexedColorSpec(idx)`, `autoColorSpec()`. Writers prefer the spec
  and fall back to resolved rgb, so theme/indexed/tint/auto colors
  survive open-edit losslessly. The custom indexed palette
  (`<colors><indexedColors>`) carries through open-edit too.
- Gradient authoring: explicit stops (`gradientStops` with positions)
  or a shading variant (`shading` index plus matching stop colors in
  `gradientColors`). Invalid combinations fail loudly in `addStyle`.
- `xf` extras `quotePrefix`/`pivotButton` round-trip (set via
  `XlsxCellStyle.hasQuotePrefix/quotePrefix/hasPivotButton/pivotButton`).
- Differential styles and conditional formatting:
  `newConditionalStyle(doc, style): int` interns a `dxf`;
  `addConditionalFormat(doc, sheet, range, rules)` attaches
  `XlsxCfRule`s (cellIs, expression, text, timePeriod, top10,
  aboveAverage, colorScale, dataBar, iconSet). Rules without
  `priority` get the next workbook-wide priority; set `dxfId: -1` for
  colorScale/dataBar/iconSet rules. `unsetConditionalFormat` removes
  one exact sqref. Readers: `getConditionalFormats`, `styles.dxfs`.
- Data validation: `addDataValidation(doc, sheet, XlsxDataValidation)`
  (types whole/decimal/list/date/time/textLength/custom; `formula1`
  required, `formula2` for between/notBetween). Reader:
  `getDataValidations`.
- Row/column styles: `setRowStyle(doc, sheet, lo, hi, idx)` records row
  `s`/`customFormat` and overwrites existing cells in those rows
  (excelize parity); `setColStyle(doc, sheet, min, max, idx)` appends a
  styled `<col>` entry and overwrites existing cells in those columns.

## W3+ P2a struct carry (sheet/workbook core)

Full excelize-style struct modeling for the worksheet/workbook core;
unmodeled elements in these groups now round-trip through open-edit
instead of dropping:

- Worksheet: `sheetPr` (tabColor, outlinePr, pageSetUpPr, codeName,
  filterMode, sync/transition flags), `sheetViews` (zoom, gridline and
  ruler flags, pane, selections), full `sheetFormatPr` (default row
  height, custom/zero height, thick flags, outline levels), row attrs
  (`spans`, `customHeight`, `outlineLevel`, `collapsed`, `thickTop`/
  `thickBot`, `ph` via `sheets[i].rowProps`), col `phonetic`.
  `setRowHeight` now also records `customHeight`.
- Workbook: `fileVersion`, full `workbookPr`, `workbookProtection`
  (public fields on `XlsxDoc`), modeled `bookViews` (including
  `activeTab`), sheet `state` (`setSheetState`), and full `calcPr`
  (calc chain modeled in W4k; dropped chains force `fullCalcOnLoad`).
- Helpers: `setActiveSheet(doc, sheet)`, `freezePanes(doc, sheet, "C3")`
  (replaces the first view pane/selections; `A1` fails loudly).

## W3+ P2b print setup

- Modeled and carried through open-edit: `printOptions`,
  `pageMargins`, `pageSetup` (including the printer-settings `r:id`,
  carried as a value; rels preservation is P2d), `headerFooter`
  (Excel &-codes verbatim), `rowBreaks`/`colBreaks`.
- Setters: `setPrintOptions`, `setPageMargins`, `setPageSetup`
  (orientation/pageOrder/fit validation), `setHeaderFooter`,
  `addRowBreak(doc, sheet, afterRow)`, `addColBreak(doc, sheet,
  afterCol)`. Break counts emit from the brk list; a stored
  `manualBreakCount` of 0 recomputes from `man` flags.

## W3+ P2c sheet extras and preserved elements

- Typed and carried: `sheetProtection` (`protectSheet`; password and
  hash attrs store verbatim, hashing is the caller's job),
  `autoFilter` with per-column criteria (`setAutoFilter`,
  `clearAutoFilter`), `sortState` (attrs typed, conditions carried as
  inner XML like excelize), `phoneticPr`, `ignoredErrors`, and the
  `drawing`/`legacyDrawing`/`legacyDrawingHF`/`picture` r:id
  references plus `tableParts` r:ids (`addTablePartRef`). Relationship
  targets for carried drawing/table parts ride along with P2d rels
  preservation; until then the r:ids are preserved in sheet XML.
- Inner-XML preservation (excelize `xlsxInnerXML` parity) for the
  long tail, re-emitted verbatim in schema position:
  `sheetCalcPr`, `protectedRanges`, `scenarios`, `dataConsolidate`,
  `customSheetViews`, `customSheetProps`, `cellWatches`, `smartTags`,
  `oleObjects`, `controls`, `webPublishItems`, `AlternateContent`,
  `drawingHF`, `extLst` (reader field: `preserved`).
- Worksheet emission now follows full schema sequence order
  (sheetCalcPr/protection/filter/sort slots before merges, tail slots
  after breaks), replacing the earlier merges-right-after-sheetData
  placement.

## W3+ P2d package graph and remaining workbook structs

- Workbook: `conformance` attr, `functionGroups`,
  `externalReferences`, `pivotCaches`, `fileRecoveryPr` modeled;
  `fileSharing`, `AlternateContent`, `oleSize`,
  `customWorkbookViews`, `smartTagPr`/`smartTagTypes`,
  `webPublishing`, `webPublishObjects`, `extLst` carried as preserved
  inner XML in schema position.
- Package graph: every `.rels` part parses into owner-keyed
  `packageRels` at open. Workbook rels regenerate with ids that skip
  ids reserved by surviving carried entries (superseded
  worksheet/styles/theme/SST entries drop out), so modeled references
  keep source ids (`pivotCache`, `externalReference`). Sheet rels
  merge generated hyperlink entries (`rIdH<n>`, skipping carried ids)
  with surviving carried entries (drawing/table/comments keep source
  ids). Root rels merge the same way (collisions remap to `rIdC<n>`).
  Rels parts for other owners (drawings, pivot tables) regenerate
  verbatim from the graph. Content-type Defaults and Overrides carry
  through for parts that still ship (calcChain overrides drop with
  the part); modeled overrides always win.
- App props: scalar fields modeled (`XlsxAppProps`); when present the
  writer also regenerates `HeadingPairs`/`TitlesOfParts` from the
  sheet list. Custom props keep `vt:*` types and pids
  (`customPropsTyped`); the string table overlays only values the
  caller actually changed.

## W3+ P3 edit operations

- `clearCell(doc, sheet, ref)` removes one cell (absent cells fail
  loudly; string SST total decrements).
- `removeMerge(doc, sheet, ref)` removes by bounds in any corner
  spelling; `removeHyperlink(doc, sheet, ref): int` removes by exact
  stored ref and returns the count. Absent targets fail loudly.
- `removeSheet(doc, sheet)` drops the sheet with its scoped defined
  names and carried sheet rels (sheet-owned parts stay orphaned in
  `rawParts`); `activeTab` follows the previously active sheet or
  resets to 0. Removing the last sheet fails loudly.
- `renameSheet(doc, sheet, newName)` validates like `addSheet`,
  follows scoped defined-name scopes, and rewrites internal
  hyperlink location prefixes (plain or quoted). Formula and
  defined-name *text* references are not rewritten.
- `moveSheet(doc, sheet, newIndex)` reorders workbook sheets;
  `activeTab` follows the active sheet.

## W4a chartsheets

- Chartsheets carry through open-edit verbatim: the builder sheet
  carries `isChartSheet`/`chartPart`, the part rides in `rawParts`,
  workbook rels regenerate as `/chartsheet`, and content types emit
  the chartsheet override. Workbook order (charts before worksheets
  included) and sheet state/activeTab behave as for worksheets.
- Setting cells on a chartsheet fails loudly; worksheet content
  smuggled onto one fails at save. A chartsheet whose part is missing
  from the package still fails loudly at open. Dialog/macrosheets
  (kind `other`) still fail loudly. Chart authoring itself is out of
  scope; chart parts are carried, not generated.
- Reader: `sheetKinds` maps sheet names to
  `worksheet`/`chartsheet`/`other` from workbook rel types.

## W4b array formulas

- Array and dataTable formulas preserve on open-edit: type, ref, and
  dataTable inputs (`dt2D`/`dtr`/`r1`/`r2`, now parsed into
  `CellFormula`) ride on the anchor cell; range members hydrate as
  plain cached values.
- Authoring: `setCellArrayFormula(doc, sheet, ref, formula)`,
  `setCellArrayFormulaValue(..., cached: float)`,
  `setCellArrayFormulaStr(..., cached: string)` write the anchor
  cell only; member cells are ordinary setters.

## W4c tables

- `addTable(doc, sheet, XlsxTable): int` authors a ListObject:
  generates `xl/tables/table<N>.xml` (autoFilter, tableColumns,
  tableStyleInfo), the sheet rel (`rIdT<n>`, skipping carried ids),
  the `tableParts` entry, and the content-type override. Returns the
  assigned part number.
- Columns derive from string header cells when not given (missing,
  blank, non-string, or duplicate headers fail loudly). Names
  auto-assign `Table<N>`; explicit names follow defined-name rules
  (no spaces, not a cell reference) and must be workbook-unique.
  Overlapping ranges and single-row tables fail loudly. Carried
  tables from open-edit are preserved (P2c/P2d) but not
  name/overlap-checked against new ones.
- Options mirror excelize `Table`: `styleName` (empty omits the name
  attr, host default style), row/column stripe and first/last column
  flags, `headerRowCount`/`showHeaderRow`, `totalsRowCount` (autoFilter
  ref excludes totals rows), `noAutoFilter`, explicit
  `autoFilterRef` and `columns`.

## W4d pictures

- `addPicture(doc, sheet, XlsxPicture)` anchors a picture over cells
  (one-cell anchor) and `addPictureFromFile(doc, sheet, cell, path)`
  reads bytes from disk. Extensions follow excelize
  `supportedImageTypes` (`jpg` to `jpeg`, `tif` to `tiff`); empty ext
  sniffs png/jpeg/gif/bmp magic. Sizes derive from png/gif/bmp/jpeg
  headers at 9525 EMU/px unless `widthEmu`/`heightEmu` are given
  (required for svg/emf/wmf/etc.). Identical bytes+ext dedupe to one
  media part. Returns the media number.
- Emission: authored media under `xl/media/image<N>.<ext>` (numbering
  skips carried media), one generated drawing part per sheet with
  `rIdD<n>` sheet rel, drawing rels to media, content-type Defaults
  per extension plus drawing Overrides.
- Sheets with a carried drawing part merge new anchors into it
  (existing anchors untouched, cNvPr ids continue past the carried
  max, drawing rels merged). A carried drawing reference whose part
  is missing fails loudly at add/save.

## W4e comments

- `addComment(doc, sheet, cell, XlsxComment{author, text, widthPt,
  heightPt})` authors legacy comments: generated
  `xl/comments/comment<N>.xml` authors/commentList, VML note shapes
  in `xl/drawings/vmlDrawing<N>.vml` (anchor from cell and size,
  108x59.25pt defaults), sheet rels (`rIdC`/`rIdV` skipping carried
  ids), `<legacyDrawing>` wiring, and content-type overrides.
  `removeComment` drops authored comments by cell.
- Sheets with carried comments/VML merge: new authors/comments append
  to the carried parts (authors deduped by name, shape ids continue
  past the carried max). Missing carried parts fail loudly.
- Reader: `getComments(f, sheet)` resolves legacy comments (author,
  ref, text) via the sheet `/comments` rel. Threaded comments are
  not read or authored.

## W4f rich text

- Rich runs survive open-edit for shared-string and inline-string
  cells (per-run `rPr` fonts re-emit, theme/indexed colors stay raw
  specs). Plain entries stay plain; single unformatted runs normalize
  to plain SST entries. Phonetic (`rPh`) runs are not preserved.
- `setCellRichText(doc, sheet, ref, runs)` authors rich cells from
  reader-model `XlsxRichRun`s (cumulative 32767 UTF-16 truncation).
- Reader fix bundled: `siText` and rich-run parsing now follow
  document order for mixed `<t>`/`<r>` entries instead of hoisting
  direct `<t>` runs first.

## W4g insert/delete rows and columns

- `insertRows`/`deleteRows`/`insertCols`/`deleteCols(doc, sheet, at,
  count = 1)` shift cells, merges (expand/shrink/drop), row/col
  geometry and styles, hyperlinks, CF/DV sqrefs, authored tables,
  picture/comment anchors, breaks, and freeze panes.
- Formula references rewrite workbook-wide through the efp tokenizer:
  qualified refs to the target sheet plus unqualified refs on it
  (absolute `$` refs shift too, structural-edit semantics). Deletes
  turn refs into deleted bands into `#REF!` and shrink ranges;
  defined names and internal hyperlink locations follow. Rewritten
  formulas re-render through the tokenizer (quote normalization).
- Not rewritten: carried parts' internal refs (pivot caches, carried
  tables), conditional-format rule formulas. Chartsheets reject
  structural edits; inserts that would push cells past the grid fail
  loudly.

## W4h threaded comments

- Reader: `getThreadedComments(f, sheet)` resolves threaded comments
  (ref, GUIDs, author display name, text, done) via the sheet
  `/threadedComment` rel and the persons part (`getPersons`).
- Authoring: `addThreadedComment(doc, sheet, cell, XlsxThreadedComment)`
  resolves/creates persons by display name with deterministic
  FNV-derived GUIDs, generates threadedComments and persons parts,
  workbook `/person` and sheet `/threadedComment` rels (skipping
  carried ids), and content-type overrides.
- Carried threaded parts merge by appending comments; the persons
  part regenerates from the builder person list (carried userIds
  preserved). Worksheet roots gain `xmlns:x14`/`xmlns:xm`/`xmlns:mc`
  declarations when preserved extLst/AlternateContent content is
  present.

## W4i sparklines

- Reader: `getSparklines(f, sheet)` parses x14 sparkline groups from
  the sheet `extLst` (attrs, colors in attrs or DrawingML child form,
  date-axis ref, sparkline f/sqref pairs).
- Authoring: `addSparklineGroup(doc, sheet, XlsxSparklineGroup)`
  appends groups merged into the carried sparkline ext (single
  `extLst`, carried groups verbatim); worksheet roots gain
  `xmlns:x14`/`xmlns:xm` declarations when sparklines are present.
  Builder `sparklines` holds authored-new groups only; carried groups
  read through `getSparklines` on the source and ride in preserved
  `extLst`.

## W4j pivots

- `addPivotTable(doc, sheet, XlsxPivotOptions): cacheId` authors a
  minimal pivot (documented subset of excelize `AddPivotTable`):
  same-sheet data range with string headers, row/col/filter fields
  by header name, data fields (sum/count/average/min/max/product/
  countNums/stdDev/stdDevp/var/varp with numeric validation), grand
  total flags, style name. Cache fields/records generate from
  current builder cells at save (blanks as `<m/>`, values through
  sharedItems), definition carries `refreshOnLoad="1"` so hosts
  rebuild layout. No value filters, grouping, or calculated fields.
- Parts: pivotCacheDefinition + records (numbering and cacheIds skip
  carried), pivotTable definition, workbook `/pivotCacheDefinition`
  rel, sheet `/pivotTable` rel, definition rels to records, and
  content-type overrides. `removePivotTable` drops authored pivots
  by name. Carried pivots preserve verbatim (P2c/P2d).

## W4k modeled calcChain

- `xl/calcChain.xml` parses tolerantly into
  `XlsxCalcChainEntry` records (sheetId-keyed, `l/s/t/a` flags kept).
  Saves re-emit the chain minus entries for cells edited through
  setters/`clearCell` (dirty tracking in `putCell`) and sheets that
  no longer exist. Structural insert/delete drops the chain and
  forces `fullCalcOnLoad`; unparseable/absent source chains behave
  the same. Fresh builds emit no chain.

## W4l charts

- `addChart(doc, sheet, XlsxChart)` authors line/bar/col/area charts
  from a same-sheet data range (header row = series names, first
  column or `categoriesRange` = categories, numeric values required).
  Returns the chart part number; numbering skips carried chart parts.
- Emission: `xl/charts/chart<N>.xml` chartSpace with cached
  series/category values read from current cells at save, two-cell
  drawing anchors merged into the sheet drawing (shared with
  pictures), drawing rels, and content-type overrides.
- Subset: no combo/scatter/pie charts, no per-point formatting, no
  data labels; title is a single rich-text run.

See `tests/t_xlsx_write.nim` (95/95: W1 cells, W2 extras, W3 styles,
W4 built-file edits, LibreOffice round-trip with byte-exact theme,
error/shared-formula fidelity, calcChain drop, chartsheet refusal,
W3+ P0/P1 fidelity and styles depth, P2a struct carry, P2b print,
P2c sheet extras, P2d package graph, P3 edit ops, W4a chartsheets,
W4b array formulas, W4c tables, W4d pictures, W4e comments,
W4f rich text, W4g insert/delete, W4h threaded comments,
W4i sparklines, W4j pivots, W4k calcChain, W4l charts).

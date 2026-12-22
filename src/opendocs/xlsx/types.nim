## Copyright (c) 2026 nimbase (MIT, see LICENSE at repo root).
## Portions derived from excelize (https://github.com/qax-os/excelize,
## commit 0434413, 2026-09-18): Copyright (c) 2016-2026 The excelize
## Authors, Copyright (c) 2011-2017 Geoffrey J. Teale, BSD-3-Clause.
## SPDX-License-Identifier: MIT AND BSD-3-Clause
##
## Spreadsheet `.xlsx`/`.xlsm`/`.xltx`/`.xltm`/`.xlam` (OOXML
## SpreadsheetML) reader model.
##
## Lazy like excelize: the package stays in `archive` (or spilled files) and
## sheets / shared strings parse on first access, then cache in `sheets`.

type
  XlsxError* = object of CatchableError

  CellType* = enum
    ## `t` attribute of a cell. `ctyUnset` mirrors excelize (`CellTypeUnset`):
    ## an absent `t` still resolves as a number.
    ctyUnset
    ctyBool
    ctyDate
    ctyError
    ctyFormula ## `t="str"` (formula-string cached value)
    ctyInlineString
    ctyNumber
    ctySharedString

  CellFormula* = object
    content*: string
    ftype*: string ## normal/array/shared/dataTable, "" = plain
    si*: int ## shared-formula index, -1 = absent
    `ref`*: string ## shared-formula range, "" = absent
    dt2d*: bool ## dataTable: two-dimensional table
    dtr*: bool ## dataTable: row-oriented (vs column)
    r1*: string ## dataTable first input cell, "" = absent
    r2*: string ## dataTable second input cell, "" = absent

  Cell* = object
    col*: int ## 1-based column (positional fallback resolved at parse)
    row*: int ## 1-based row (positional fallback resolved at parse)
    styleIdx*: int
    cellType*: CellType
    raw*: string ## `v` content, unformatted
    hasFormula*: bool
    formula*: CellFormula
    inlineText*: string ## resolved `is` text (rich runs concatenated)
    isNode*: XmlNode ## inline `is` element for lazy rich runs, nil otherwise

  XlsxRow* = object
    r*: int ## 1-based row number (positional fallback resolved at parse)
    cells*: seq[Cell]
    hidden*: bool
    height*: float ## -1 = absent
    styleIdx*: int ## `s` attr, -1 = absent
    customFormat*: bool ## `customFormat` attr
    spans*: string ## `spans` attr, "" when absent
    customHeight*: bool ## `customHeight` attr
    outlineLevel*: int ## `outlineLevel` attr, -1 = absent
    collapsed*: bool ## `collapsed` attr
    thickTop*: bool ## `thickTop` attr
    thickBot*: bool ## `thickBot` attr (row spelling)
    ph*: bool ## `ph` attr (phonetic)

  XlsxMerge* = object
    `ref`*: string ## range as written (`A1:B2` or `A1`)
    firstRow*, lastRow*: int ## normalized 1-based row bounds
    firstCol*, lastCol*: int ## normalized 1-based column bounds
    anchorRow*, anchorCol*: int ## first stored cell in the range, 0 = none
    value*: string ## populated by `getMergeCells`, not during parsing

  XlsxDefinedName* = object
    name*: string
    refersTo*: string ## raw target with one leading `=` removed
    scope*: string ## `Workbook` or the owning sheet name
    hidden*: bool
    comment*: string

  XlsxHyperlink* = object
    cell*: string ## stored reference, which may be a range
    target*: string ## external URL, `""` for internal jumps
    location*: string ## internal destination, `""` for external links
    display*: string
    tooltip*: string

  XlsxCfvo* = object
    ## One colorScale/dataBar/iconSet threshold (`cfvo` element).
    voType*: string ## "min", "max", "num", "percent", "formula", ...
    val*: string ## threshold value as written, "" when absent

  XlsxCfRule* = object
    ## One conditional-formatting rule (excelize `xlsxCfRule` parity).
    ## `cfType` values: cellIs, expression, text, timePeriod, top10,
    ## aboveAverage, colorScale, dataBar, iconSet.
    cfType*: string
    priority*: int
    dxfId*: int ## differential style index, -1 = none
    stopIfTrue*: bool
    operator*: string ## cellIs/text operator, "" when absent
    text*: string ## text rule operand, "" when absent
    timePeriod*: string ## timePeriod operand, "" when absent
    rank*: int
    hasRank*: bool
    percent*: bool
    bottom*: bool
    aboveAverage*: bool
    equalAverage*: bool
    formulas*: seq[string] ## `<formula>` children in file order
    cfvos*: seq[XlsxCfvo] ## colorScale/dataBar/iconSet thresholds
    colors*: seq[XlsxColorSpec] ## colorScale colors in file order
    color*: XlsxColorSpec ## dataBar color (hasColor gates emission)
    hasColor*: bool
    negativeColor*: XlsxColorSpec ## dataBar negative color
    hasNegativeColor*: bool
    iconSet*: string ## iconSet preset name, "" when absent
    showValue*: bool
    hasShowValue*: bool
    reverseIcons*: bool
    dataBarMinLength*: int ## dataBar minLength attr, 0 = absent
    dataBarMaxLength*: int ## dataBar maxLength attr, 0 = absent

  XlsxConditionalFormatting* = object
    ## One `conditionalFormatting` block: sqref plus its rules.
    sqref*: string
    rules*: seq[XlsxCfRule]

  XlsxDataValidation* = object
    ## One `dataValidation` rule (excelize `DataValidation` parity).
    ## `dvType` values: none, whole, decimal, list, date, time,
    ## textLength, custom.
    sqref*: string
    dvType*: string
    operator*: string
    allowBlank*: bool
    showDropDown*: bool ## raw `showDropDown` attr (OOXML inverted sense)
    showErrorMessage*: bool
    showInputMessage*: bool
    errorStyle*: string
    errorTitle*: string
    error*: string
    promptTitle*: string
    prompt*: string
    formula1*: string
    formula2*: string


  XlsxCol* = object
    min*, max*: int ## 1-based inclusive column range
    width*: float ## explicit width; valid only when hasWidth is true
    hasWidth*: bool
    hidden*: bool
    bestFit*: bool
    customWidth*: bool
    outlineLevel*: int
    collapsed*: bool
    styleIdx*: int ## `style` attr (cellXfs index), valid only when hasStyle
    hasStyle*: bool
    phonetic*: bool ## `phonetic` attr

  XlsxColorSpec* = object
    ## Raw color as written in styles.xml (excelize `xlsxColor` parity):
    ## kind "rgb" (raw hex, 6 or 8 digits), "theme" (theme index plus
    ## tint), "indexed" (legacy palette index), or "auto". Empty kind
    ## means no color element was present. Writers prefer the spec and
    ## fall back to the resolved `Color`, so open-edit re-emits theme
    ## and indexed colors losslessly instead of baking them to rgb.
    kind*: string
    rgb*: string
    theme*: int
    indexed*: int
    tint*: float

  XlsxFont* = object
    ## Run font, excelize `Font` parity (`xmlStyles.go:342`) plus the
    ## `rPr`-only extras excelize drops (`scheme`, integer `family`).
    ## excelize quirk preserved: the typeface travels in `name` (its
    ## `Font.Family` carries the `rFont` value, not the integer family).
    ## Used for both rich-text runs and stylesheet fonts (the two parse
    ## sites differ only in `name` vs `rFont`).
    name*: string ## typeface (`rFont`/`name`), "" when absent
    size*: float64 ## 0.0 when absent
    bold*, italic*, strike*, outline*, shadow*, condense*,
      extend*: bool
    underline*: string ## "" absent; bare `<u/>` reads `"single"`
    vertAlign*: string ## "", "baseline", "superscript", "subscript"
    scheme*: string ## `rPr` scheme, "" when absent
    charset*: int
    hasCharset*: bool
    family*: int ## `rPr` integer family, valid only when hasFamily
    hasFamily*: bool
    color*: Color ## resolved run color (rgb/theme/indexed); invalid
      ## when no `color` element or when unresolvable (e.g. no theme
      ## part, like excelize's empty-string result)
    colorSpec*: XlsxColorSpec ## raw color as written (writer lossless
      ## path); empty kind when the source carried no color element

  XlsxGradientStop* = object
    ## One `gradientFill/stop`: position plus resolved and raw color.
    position*: float
    color*: Color ## resolved stop color
    spec*: XlsxColorSpec ## raw stop color (writer lossless path)

  XlsxFill* = object
    ## Cell fill, excelize `Fill` parity (`xmlStyles.go`) with resolved
    ## colors instead of hex strings. `kind` is `"pattern"`, `"gradient"`,
    ## or `""` when the fill record is absent.
    kind*: string
    pattern*: string ## `patternType`, e.g. `"solid"`; "" when absent
    fgColor*, bgColor*: Color ## invalid when absent or `auto`
    fgSpec*, bgSpec*: XlsxColorSpec ## raw fg/bg colors (writer path)
    gradientColors*: seq[Color] ## gradient stops in file order
    gradientStops*: seq[XlsxGradientStop] ## stops with positions/specs
    gradientType*: string ## e.g. `"path"`; "" when absent
    gradientDegree*: float64 ## 0.0 when absent
    gradientLeft*, gradientRight*, gradientTop*, gradientBottom*: float64
      ## gradient geometry attrs, 0.0 when absent
    shading*: int ## gradient variant index (`styleFillVariants`
      ## order), -1 when not a gradient or unmatched

  XlsxBorderSide* = object
    ## One border edge. `style` is the raw name (`"thin"`, ...), "" when
    ## the edge carries no style; `color` is invalid when unresolvable.
    style*: string
    color*: Color
    colorSpec*: XlsxColorSpec ## raw edge color (writer lossless path)

  XlsxBorder* = object
    ## Cell border edges plus diagonal/outline flags. Sides default to
    ## empty (no style, invalid color) when the record omits them.
    left*, right*, top*, bottom*, diagonal*, vertical*,
      horizontal*: XlsxBorderSide
    diagonalUp*, diagonalDown*, outline*: bool

  XlsxAlignment* = object
    ## Cell alignment, excelize `Alignment` parity (`xmlStyles.go`).
    horizontal*, vertical*: string
    wrapText*, shrinkToFit*, justifyLastLine*: bool
    indent*, relativeIndent*: int
    readingOrder*: int
    textRotation*: int

  XlsxProtection* = object
    ## Cell protection flags. Both default false when the record or the
    ## attribute is absent (excelize `extractProtection` parity).
    hidden*, locked*: bool

  XlsxXf* = object
    ## One `cellXfs/xf` formatting record. Ids are -1 when the attribute
    ## is absent; `apply*` pairs follow the `has*` convention (absent
    ## counts as apply, matching excelize's nil-means-apply checks).
    numFmtId*: int
    fontId*, fillId*, borderId*, xfId*: int
    applyNumberFormat*, applyFont*, applyFill*, applyBorder*,
      applyAlignment*, applyProtection*: bool
    hasApplyNumberFormat*, hasApplyFont*, hasApplyFill*,
      hasApplyBorder*, hasApplyAlignment*, hasApplyProtection*: bool
    alignment*: XlsxAlignment
    hasAlignment*: bool
    protection*: XlsxProtection
    hasProtection*: bool
    quotePrefix*: bool
    hasQuotePrefix*: bool
    pivotButton*: bool
    hasPivotButton*: bool

  XlsxStyle* = object
    ## Resolved cell style (excelize `GetStyle` shape, Nim-ified): the
    ## `xf` record's number format plus resolved font/fill/border/
    ## alignment/protection. `has*` is false when the part is absent,
    ## the apply flag forbids it, or the id is out of range.
    numFmtId*: int
    fontId*, fillId*, borderId*: int ## -1 when the xf omits the id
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

  XlsxDxf* = object
    ## One `dxfs/dxf` differential formatting record (excelize
    ## `xlsxDxf` parity): inline components applied on top of a cell
    ## style by conditional formatting. A component is present only
    ## when its `has*` flag is set.
    hasFont*: bool
    font*: XlsxFont
    hasNumFmt*: bool
    numFmtId*: int
    numFmtCode*: string
    hasFill*: bool
    fill*: XlsxFill
    hasAlignment*: bool
    alignment*: XlsxAlignment
    hasBorder*: bool
    border*: XlsxBorder
    hasProtection*: bool
    protection*: XlsxProtection

  XlsxLocale* = object
    ## One locale's date-format data (excelize `languageInfo` parity):
    ## month and weekday names plus the AM/PM format. Generated from the
    ## pinned excelize commit; see `xlsx/locale_data.nim`.
    tags*: seq[string]
    monthsFull*, monthsAbbrev*, monthsNarrow*: array[12, string]
    weekdaysFull*: array[7, string]
    weekdaysAbbrev*: array[7, string]
    apFmt*: string ## e.g. `"AM/PM"`, `"午前/午後"`
    useGannen*: bool ## first-year `元` rendering (zh-TW only)

  XlsxRichRun* = object
    ## One rich-text run: text plus its direct formatting. Runs without
    ## `rPr` report `hasFont == false` (excelize nil-`Font` parity).
    text*: string
    hasFont*: bool
    font*: XlsxFont

  XlsxOutlinePr* = object
    ## `sheetPr/outlinePr` flags (excelize `xlsxOutlinePr` parity).
    applyStyles*: bool
    hasApplyStyles*: bool
    summaryBelow*: bool
    hasSummaryBelow*: bool
    summaryRight*: bool
    hasSummaryRight*: bool
    showOutlineSymbols*: bool
    hasShowOutlineSymbols*: bool

  XlsxPageSetUpPr* = object
    ## `sheetPr/pageSetUpPr` flags (excelize `xlsxPageSetUpPr` parity).
    autoPageBreaks*: bool
    fitToPage*: bool

  XlsxSheetPr* = object
    ## `sheetPr` properties (excelize `xlsxSheetPr` parity).
    syncHorizontal*: bool
    syncVertical*: bool
    syncRef*: string
    transitionEvaluation*: bool
    transitionEntry*: bool
    published*: bool
    hasPublished*: bool
    codeName*: string
    filterMode*: bool
    enableFormatConditionsCalculation*: bool
    hasEnableFormatConditionsCalculation*: bool
    tabColor*: Color ## resolved tab color, invalid when absent
    tabColorSpec*: XlsxColorSpec ## raw tab color (writer path)
    hasTabColor*: bool
    outlinePr*: XlsxOutlinePr
    hasOutlinePr*: bool
    pageSetUpPr*: XlsxPageSetUpPr
    hasPageSetUpPr*: bool

  XlsxPane* = object
    ## `sheetView/pane` freeze/split state (excelize `xlsxPane` parity).
    xSplit*: float
    ySplit*: float
    topLeftCell*: string
    activePane*: string
    state*: string ## "frozen" or "split", "" when absent

  XlsxSelection* = object
    ## `sheetView/selection` (excelize `xlsxSelection` parity).
    pane*: string
    activeCell*: string
    activeCellId*: int
    hasActiveCellId*: bool
    sqref*: string

  XlsxSheetView* = object
    ## One `sheetViews/sheetView` (excelize `xlsxSheetView` parity).
    ## Pointer-bool attributes carry `has*` flags; plain bools emit
    ## only when true.
    windowProtection*: bool
    showFormulas*: bool
    showGridLines*: bool
    hasShowGridLines*: bool
    showRowColHeaders*: bool
    hasShowRowColHeaders*: bool
    showZeros*: bool
    hasShowZeros*: bool
    rightToLeft*: bool
    tabSelected*: bool
    showRuler*: bool
    hasShowRuler*: bool
    showWhiteSpace*: bool
    hasShowWhiteSpace*: bool
    showOutlineSymbols*: bool
    defaultGridColor*: bool
    hasDefaultGridColor*: bool
    view*: string
    topLeftCell*: string
    colorId*: int
    zoomScale*: float
    zoomScaleNormal*: float
    zoomScalePageLayoutView*: float
    zoomScaleSheetLayoutView*: float
    workbookViewId*: int
    pane*: XlsxPane
    hasPane*: bool
    selections*: seq[XlsxSelection]

  XlsxSheetFormatPr* = object
    ## `sheetFormatPr` defaults (excelize `xlsxSheetFormatPr` parity).
    baseColWidth*: int
    hasBaseColWidth*: bool
    defaultColWidth*: float
    hasDefaultColWidth*: bool
    defaultRowHeight*: float
    hasDefaultRowHeight*: bool
    customHeight*: bool
    zeroHeight*: bool
    thickTop*: bool
    thickBottom*: bool
    outlineLevelRow*: int
    outlineLevelCol*: int

  XlsxCalcPr* = object
    ## Workbook `calcPr` (excelize `xlsxCalcPr` parity).
    calcId*: int
    calcMode*: string
    fullCalcOnLoad*: bool
    refMode*: string
    iterate*: bool
    iterateCount*: int
    iterateDelta*: float
    concurrentCalc*: bool
    hasConcurrentCalc*: bool
    concurrentManualCount*: int
    forceFullCalc*: bool
    calcCompleted*: bool
    calcOnSave*: bool
    fullPrecision*: bool

  XlsxWorkbookPr* = object
    ## Workbook `workbookPr` (excelize `xlsxWorkbookPr` parity).
    ## `date1904` lives on the file/doc directly, not here.
    showObjects*: string
    showBorderUnselectedTables*: bool
    hasShowBorderUnselectedTables*: bool
    filterPrivacy*: bool
    promptedSolutions*: bool
    showInkAnnotation*: bool
    hasShowInkAnnotation*: bool
    backupFile*: bool
    saveExternalLinkValues*: bool
    hasSaveExternalLinkValues*: bool
    updateLinks*: string
    codeName*: string
    hidePivotFieldList*: bool
    showPivotChartFilter*: bool
    allowRefreshQuery*: bool
    publishItems*: bool
    checkCompatibility*: bool
    autoCompressPictures*: bool
    hasAutoCompressPictures*: bool
    refreshAllConnections*: bool
    defaultThemeVersion*: string

  XlsxBookView* = object
    ## One `bookViews/workbookView` (excelize `xlsxWorkBookView` parity).
    visibility*: string
    minimized*: bool
    showHorizontalScroll*: bool
    hasShowHorizontalScroll*: bool
    showVerticalScroll*: bool
    hasShowVerticalScroll*: bool
    showSheetTabs*: bool
    hasShowSheetTabs*: bool
    xWindow*: string
    yWindow*: string
    windowWidth*: int
    hasWindowWidth*: bool
    windowHeight*: int
    hasWindowHeight*: bool
    tabRatio*: float
    hasTabRatio*: bool
    firstSheet*: int
    hasFirstSheet*: bool
    activeTab*: int
    hasActiveTab*: bool
    autoFilterDateGrouping*: bool
    hasAutoFilterDateGrouping*: bool

  XlsxWorkbookProtection* = object
    ## Workbook `workbookProtection` (excelize parity).
    lockRevision*: bool
    lockStructure*: bool
    lockWindows*: bool
    revisionsAlgorithmName*: string
    revisionsHashValue*: string
    revisionsSaltValue*: string
    revisionsSpinCount*: int
    workbookAlgorithmName*: string
    workbookHashValue*: string
    workbookSaltValue*: string
    workbookSpinCount*: int

  XlsxFileVersion* = object
    ## Workbook `fileVersion` (excelize `xlsxFileVersion` parity).
    appName*: string
    codeName*: string
    lastEdited*: string
    lowestEdited*: string
    rupBuild*: string

  XlsxPrintOptions* = object
    ## `printOptions` flags (excelize `xlsxPrintOptions` parity).
    gridLines*: bool
    gridLinesSet*: bool
    headings*: bool
    horizontalCentered*: bool
    verticalCentered*: bool

  XlsxPageMargins* = object
    ## `pageMargins` values in inches (excelize `xlsxPageMargins`).
    left*: float
    right*: float
    top*: float
    bottom*: float
    header*: float
    footer*: float

  XlsxPageSetup* = object
    ## `pageSetup` (excelize `xlsxPageSetUp` parity). Pointer-int
    ## attrs (`fitToWidth`, `fitToHeight`, `paperSize`) carry flags.
    blackAndWhite*: bool
    cellComments*: string
    copies*: int
    draft*: bool
    errors*: string
    firstPageNumber*: string
    fitToHeight*: int
    hasFitToHeight*: bool
    fitToWidth*: int
    hasFitToWidth*: bool
    horizontalDpi*: string
    rid*: string ## printer-settings rel id, "" when absent
    orientation*: string
    pageOrder*: string
    paperHeight*: string
    paperSize*: int
    hasPaperSize*: bool
    paperWidth*: string
    scale*: int
    useFirstPageNumber*: bool
    usePrinterDefaults*: bool
    verticalDpi*: string

  XlsxHeaderFooter* = object
    ## `headerFooter` (excelize `xlsxHeaderFooter` parity). Text
    ## children keep Excel &-codes verbatim.
    differentOddEven*: bool
    differentFirst*: bool
    scaleWithDoc*: bool
    hasScaleWithDoc*: bool
    alignWithMargins*: bool
    hasAlignWithMargins*: bool
    oddHeader*: string
    oddFooter*: string
    evenHeader*: string
    evenFooter*: string
    firstHeader*: string
    firstFooter*: string

  XlsxBrk* = object
    ## One manual/page `brk` (excelize `xlsxBrk` parity).
    id*: int ## row/col after which the break falls
    min*: int
    max*: int
    man*: bool ## manual break
    pt*: bool ## break is a page break (vs column/row break point)

  XlsxBreaks* = object
    ## `rowBreaks`/`colBreaks` collection (excelize `xlsxBreaks`).
    brks*: seq[XlsxBrk]
    manualBreakCount*: int ## stored attr, 0 = recompute from `man`

  XlsxCustomFilter* = object
    ## One `customFilter` criterion (operator + value).
    operator*: string
    val*: string

  XlsxCustomFilters* = object
    ## `customFilters` group (excelize `xlsxCustomFilters` parity).
    andJoin*: bool ## `and` attr: true = AND, false/absent = OR
    filters*: seq[XlsxCustomFilter]

  XlsxFilterItem* = object
    ## One picked filter value (`filters/filter` element).
    val*: string

  XlsxDateGroupItem* = object
    ## One `dateGroupItem` (excelize `xlsxDateGroupItem` parity).
    dateTimeGrouping*: string
    day*: int
    hour*: int
    minute*: int
    month*: int
    second*: int
    year*: int

  XlsxFilters* = object
    ## `filters` picked-values block (excelize `xlsxFilters` parity).
    blank*: bool
    calendarType*: string
    filters*: seq[XlsxFilterItem]
    dateGroupItems*: seq[XlsxDateGroupItem]

  XlsxColorFilter* = object
    ## `colorFilter` (excelize `xlsxColorFilter` parity).
    cellColor*: bool ## true = fill color, false = font color
    dxfId*: int

  XlsxDynamicFilter* = object
    ## `dynamicFilter` (excelize `xlsxDynamicFilter` parity).
    filterType*: string ## "today", "aboveAverage", ...
    val*: float
    valIso*: string
    maxValIso*: string

  XlsxIconFilter* = object
    ## `iconFilter` (excelize `xlsxIconFilter` parity).
    iconId*: int
    iconSet*: string

  XlsxTop10Filter* = object
    ## AutoFilter `top10` (excelize `xlsxTop10` parity; distinct from
    ## the conditional-formatting top10 rule attrs).
    filterVal*: float
    percent*: bool
    top*: bool
    val*: float

  XlsxFilterColumn* = object
    ## One `filterColumn` (excelize `xlsxFilterColumn` parity).
    colId*: int
    hiddenButton*: bool
    showButton*: bool
    customFilters*: XlsxCustomFilters
    hasCustomFilters*: bool
    filters*: XlsxFilters
    hasFilters*: bool
    colorFilter*: XlsxColorFilter
    hasColorFilter*: bool
    dynamicFilter*: XlsxDynamicFilter
    hasDynamicFilter*: bool
    iconFilter*: XlsxIconFilter
    hasIconFilter*: bool
    top10*: XlsxTop10Filter
    hasTop10*: bool

  XlsxAutoFilter* = object
    ## `autoFilter` range plus per-column criteria (excelize parity).
    `ref`*: string
    columns*: seq[XlsxFilterColumn]

  XlsxSortState* = object
    ## `sortState` attrs plus raw condition children XML (excelize
    ## keeps conditions as inner XML, `Content`).
    columnSort*: bool
    caseSensitive*: bool
    sortMethod*: string
    `ref`*: string
    conditionsXml*: string ## serialized `sortCondition` children

  XlsxSheetProtection* = object
    ## `sheetProtection` (excelize `xlsxSheetProtection` parity).
    ## Boolean attrs mean "locked down" when true (the operation is
    ## disallowed); writers emit true flags only.
    algorithmName*: string
    password*: string ## stored verbatim (plain or pre-hashed)
    hashValue*: string
    saltValue*: string
    spinCount*: int
    sheet*: bool
    objects*: bool
    scenarios*: bool
    formatCells*: bool
    formatColumns*: bool
    formatRows*: bool
    insertColumns*: bool
    insertRows*: bool
    insertHyperlinks*: bool
    deleteColumns*: bool
    deleteRows*: bool
    selectLockedCells*: bool
    sort*: bool
    autoFilter*: bool
    pivotTables*: bool
    selectUnlockedCells*: bool

  XlsxPhoneticPr* = object
    ## `phoneticPr` (excelize `xlsxPhoneticPr` parity).
    alignment*: string
    fontId*: int
    hasFontId*: bool
    phoneticType*: string

  XlsxIgnoredError* = object
    ## One `ignoredError` range flag set (excelize parity).
    sqref*: string
    evalError*: bool
    twoDigitTextYear*: bool
    numberStoredAsText*: bool
    formula*: bool
    formulaRange*: bool
    unlockedFormula*: bool
    emptyCellReference*: bool
    listDataValidation*: bool
    calculatedColumn*: bool

  XlsxPreservedElement* = object
    ## An unmodeled worksheet child carried as serialized XML
    ## (excelize `xlsxInnerXML` parity for long-tail elements).
    tag*: string ## local element name (schema slot)
    xml*: string ## serialized element, re-emitted verbatim

  XlsxRelEntry* = object
    ## One package relationship (excelize `xlsxRelationship` parity).
    id*: string
    target*: string
    relType*: string
    targetMode*: string ## "" = Internal

  XlsxContentDefault* = object
    ## One `[Content_Types].xml` Default entry.
    extension*: string
    contentType*: string

  XlsxContentOverride* = object
    ## One `[Content_Types].xml` Override entry.
    partName*: string ## with leading `/`, as written
    contentType*: string

  XlsxFunctionGroup* = object
    ## One workbook `functionGroup` name.
    name*: string

  XlsxPivotCache* = object
    ## One `pivotCaches/pivotCache` reference.
    cacheId*: int
    rid*: string

  XlsxFileRecoveryPr* = object
    ## Workbook `fileRecoveryPr` flags (excelize parity).
    autoRecover*: bool
    crashSave*: bool
    dataExtractLoad*: bool
    repairLoad*: bool

  XlsxAppProps* = object
    ## Scalar `docProps/app.xml` fields (excelize app props parity).
    ## `HeadingPairs`/`TitlesOfParts` are not stored: the writer
    ## regenerates them from the sheet list when these are present.
    `template`*: string
    manager*: string
    company*: string
    linksUpToDate*: bool
    hasLinksUpToDate*: bool
    docSecurity*: int
    hasDocSecurity*: bool
    scaleCrop*: bool
    hasScaleCrop*: bool
    application*: string
    appVersion*: string

  XlsxCustomProp* = object
    ## One typed `docProps/custom.xml` property (vt:* child kept).
    name*: string
    vtType*: string ## e.g. "lpwstr", "i4", "bool", "filetime"
    text*: string ## raw value text as written
    pid*: int
    hasPid*: bool

  XlsxCommentInfo* = object
    ## One reader-side comment (legacy `comments.xml` entry).
    `ref`*: string ## anchor cell ref as written
    author*: string ## resolved author name, "" when unknown
    authorId*: int ## index into the part authors table, -1 = absent
    text*: string ## concatenated text content

  XlsxPerson* = object
    ## One `persons/person` identity (threaded comments).
    id*: string ## GUID as written, braces included
    displayName*: string
    userId*: string

  XlsxThreadedComment* = object
    ## One threaded comment (reader info and authoring input).
    ## Authoring: `author` is the display name resolved/created in
    ## the persons list; `personId` assigns at add time.
    `ref`*: string
    id*: string ## GUID as written
    personId*: string
    author*: string ## resolved display name (reader) / input name
    text*: string
    done*: bool

  XlsxSparkline* = object
    ## One `x14:sparkline` (data `f` + location `sqref`).
    dataRef*: string
    sqref*: string

  XlsxSparklineGroup* = object
    ## One `x14:sparklineGroup` (excelize `xlsxX14SparklineGroup` parity).
    sparkType*: string ## "line", "col", "winloss"; "" = line
    manualMax*: float
    hasManualMax*: bool
    manualMin*: float
    hasManualMin*: bool
    lineWeight*: float
    dateAxis*: bool
    dateRef*: string ## date-axis range, "" when absent
    displayEmptyCellsAs*: string
    markers*: bool
    high*: bool
    low*: bool
    first*: bool
    last*: bool
    negative*: bool
    displayXAxis*: bool
    displayHidden*: bool
    minAxisType*: string
    maxAxisType*: string
    rightToLeft*: bool
    seriesColor*: XlsxColorSpec
    negativeColor*: XlsxColorSpec
    axisColor*: XlsxColorSpec
    markersColor*: XlsxColorSpec
    firstColor*: XlsxColorSpec
    lastColor*: XlsxColorSpec
    highColor*: XlsxColorSpec
    lowColor*: XlsxColorSpec
    sparklines*: seq[XlsxSparkline]

  XlsxCalcChainEntry* = object
    ## One `calcChain/c` entry (excelize `xlsxCalcChainC` parity):
    ## `i` matches workbook `sheetId` (excelize `deleteCalcChain`
    ## keys on sheetID), `r` is the cell ref as written.
    sheetId*: int
    `ref`*: string
    l*: bool
    s*: bool
    t*: bool
    a*: bool

  XlsxSheet* = object
    name*: string
    sheetId*: int
    kind*: string ## "worksheet" (parseSheet only parses worksheets)
    state*: string ## visible/hidden/veryHidden, "" = visible
    part*: string ## package path of the sheet XML
    parsed*: bool
    dimension*: string ## used-range ref, "" = absent
    codeName*: string ## VBA object name from `<sheetPr>`, "" = absent
    pr*: XlsxSheetPr ## parsed `<sheetPr>`, valid when hasPr
    hasPr*: bool
    views*: seq[XlsxSheetView] ## parsed `<sheetViews>` in file order
    formatPr*: XlsxSheetFormatPr ## parsed `<sheetFormatPr>`
    rows*: seq[XlsxRow]
    merges*: seq[XlsxMerge] ## in file order; first listed wins overlaps
    hyperlinks*: seq[XlsxHyperlink] ## in file order
    conditionalFormats*: seq[XlsxConditionalFormatting] ## in file order
    dataValidations*: seq[XlsxDataValidation] ## in file order
    printOptions*: XlsxPrintOptions ## parsed `<printOptions>`
    hasPrintOptions*: bool
    pageMargins*: XlsxPageMargins ## parsed `<pageMargins>`
    hasPageMargins*: bool
    pageSetup*: XlsxPageSetup ## parsed `<pageSetup>`
    hasPageSetup*: bool
    headerFooter*: XlsxHeaderFooter ## parsed `<headerFooter>`
    hasHeaderFooter*: bool
    rowBreaks*: XlsxBreaks ## parsed `<rowBreaks>`
    hasRowBreaks*: bool
    colBreaks*: XlsxBreaks ## parsed `<colBreaks>`
    hasColBreaks*: bool
    autoFilter*: XlsxAutoFilter ## parsed `<autoFilter>`
    hasAutoFilter*: bool
    sortState*: XlsxSortState ## parsed `<sortState>`
    hasSortState*: bool
    sheetProtection*: XlsxSheetProtection ## parsed `<sheetProtection>`
    hasSheetProtection*: bool
    phoneticPr*: XlsxPhoneticPr ## parsed `<phoneticPr>`
    hasPhoneticPr*: bool
    ignoredErrors*: seq[XlsxIgnoredError] ## parsed `<ignoredErrors>`
    hasIgnoredErrors*: bool
    drawingRid*: string ## `<drawing r:id>`, "" when absent
    legacyDrawingRid*: string ## `<legacyDrawing r:id>`
    legacyDrawingHfRid*: string ## `<legacyDrawingHF r:id>`
    pictureRid*: string ## `<picture r:id>` (background image)
    tableParts*: seq[string] ## `<tableParts>` r:ids in file order
    hasTableParts*: bool
    sparklines*: seq[XlsxSparklineGroup] ## parsed x14 sparkline groups
    preserved*: seq[XlsxPreservedElement] ## inner-XML carry slots
    cols*: seq[XlsxCol] ## in file order; last matching range wins
    defaultColWidth*: float
    hasDefaultColWidth*: bool
    baseColWidth*: int
    hasBaseColWidth*: bool

  XlsxNamedStyle* = object
    ## One `cellStyles/cellStyle` named-style entry (excelize
    ## `xlsxCellStyle` parity). Optional attributes carry `has*` flags
    ## so absence round-trips distinctly from a false/0 value.
    name*: string
    xfId*: int ## index into `cellStyleXfs`
    builtinId*: int
    hasBuiltinId*: bool
    iLevel*: int
    hasILevel*: bool
    hidden*: bool
    hasHidden*: bool
    customBuiltin*: bool
    hasCustomBuiltin*: bool

  XlsxStylesheet* = object
    ## `xl/styles.xml` contents: custom format codes, the full `cellXfs`
    ## record table, font/fill/border tables, and the legacy indexed-
    ## color palette consulted by color resolution.
    numFmts*: Table[int, string] ## custom numFmtId -> format code
    cellStyleXfs*: seq[XlsxXf] ## `cellStyleXfs/xf` named-style masters
    cellXfs*: seq[XlsxXf] ## `cellXfs/xf` records in file order
    cellStyles*: seq[XlsxNamedStyle] ## `cellStyles/cellStyle` entries
    dxfs*: seq[XlsxDxf] ## `dxfs/dxf` differential records
    fonts*: seq[XlsxFont] ## `fonts/font` records in file order
    fills*: seq[XlsxFill] ## `fills/fill` records in file order
    borders*: seq[XlsxBorder] ## `borders/border` records in file order
    indexedColors*: seq[string] ## custom palette entries (raw `rgb`)

  XlsxFormatInfo* = object
    ## What `formattedCellValue` decided (P7): whether a number format
    ## applied, which one, and the rendered text when it did.
    applied*: bool
    numFmtId*: int
    code*: string ## builtin code or custom format code
    builtin*: bool
    text*: string ## rendered value when applied, raw value otherwise

const
  XlsxMaxRows* = 1048576 ## SpreadsheetML row limit
  XlsxMaxCols* = 16384 ## SpreadsheetML column limit (XFD)
  DefaultXlsxSpillThresholdBytes* = 64 * 1024 * 1024
    ## Spill parts to temp files when total inflated size exceeds this.
  DefaultXlsxSpillCapBytes* = 512 * 1024 * 1024
    ## Hard cap on total bytes spilled to disk (zip-bomb guard).

type
  XlsxReadOpts* = object
    spillThresholdBytes*: int = DefaultXlsxSpillThresholdBytes
      ## >0: spill when total inflated size exceeds it; 0: always spill;
      ## <0: never spill (pure in-memory).
    spillCapBytes*: int = DefaultXlsxSpillCapBytes
      ## Total spilled bytes allowed (<=0 selects the default cap).
    spillDir*: string = ""
      ## Parent for the spill dir ("" = system temp dir).
    rawCellValue*: bool = false
      ## Return raw values without number-format application (Phase B
      ## formatting honors this; Phase A readers are always raw).

type
  XlsxFileObj* = object
    ## Package handle contents (see `XlsxFile`). Split out so a
    ## `=destroy` hook can clean up the spill dir.
    archive*: ZipArchive
    spillDir*: string ## "" = memory mode
    opts*: XlsxReadOpts
    sheetOrder*: seq[string] ## all sheets in workbook order
    sheetParts*: Table[string, string] ## canonical name -> sheet part path
    sheetIds*: Table[string, int] ## canonical name -> sheetId
    sheetStates*: Table[string, string] ## canonical name -> sheet state
    sheetKinds*: Table[string, string] ## name -> worksheet/chartsheet/other
    workbookPr*: XlsxWorkbookPr ## parsed `<workbookPr>` attrs
    hasWorkbookPr*: bool
    fileVersion*: XlsxFileVersion ## parsed `<fileVersion>` attrs
    hasFileVersion*: bool
    workbookProtection*: XlsxWorkbookProtection ## parsed protection
    hasWorkbookProtection*: bool
    bookViews*: seq[XlsxBookView] ## parsed `<bookViews>` in file order
    calcPr*: XlsxCalcPr ## parsed `<calcPr>` attrs
    hasCalcPr*: bool
    calcChain*: seq[XlsxCalcChainEntry] ## parsed calc chain entries
    hasCalcChain*: bool
    conformance*: string ## workbook root `conformance` attr
    functionGroups*: seq[XlsxFunctionGroup] ## parsed function groups
    functionGroupsCount*: int ## stored builtInGroupCount attr
    hasFunctionGroups*: bool
    externalReferences*: seq[string] ## externalReference r:ids
    hasExternalReferences*: bool
    pivotCaches*: seq[XlsxPivotCache] ## parsed pivot cache refs
    hasPivotCaches*: bool
    fileRecoveryPr*: XlsxFileRecoveryPr ## parsed recovery flags
    hasFileRecoveryPr*: bool
    preservedWorkbook*: seq[XlsxPreservedElement] ## inner-XML slots
    rels*: Table[string, seq[XlsxRelEntry]] ## owner part -> rels
      ## ("" owner = package root `_rels/.rels`)
    contentDefaults*: seq[XlsxContentDefault] ## content-type Defaults
    contentOverrides*: seq[XlsxContentOverride] ## content-type Overrides
    hasContentTypes*: bool
    appProps*: XlsxAppProps ## parsed `docProps/app.xml` scalars
    hasAppProps*: bool
    customPropsList*: seq[XlsxCustomProp] ## typed custom props
    definedNames*: seq[XlsxDefinedName] ## workbook order
    sheets*: Table[string, XlsxSheet] ## parsed-sheet cache
    sstLoaded*: bool
    sharedStrings*: seq[string]
    sstNodes*: seq[XmlNode] ## `si` elements, filled with sharedStrings
    themeLoaded*: bool
    themeColors*: array[10, string] ## lt1/dk1/lt2/dk2/accent1-6/hlink/folHlink
    date1904*: bool ## workbook date system (Phase B formatting)
    styles*: XlsxStylesheet ## eager stylesheet (missing part -> empty)

  XlsxFile* = ref XlsxFileObj
    ## Owns the package for its lifetime: `archive` in memory mode, or the
    ## spill dir on disk. Close with `closeXlsx` (also runs on destroy).

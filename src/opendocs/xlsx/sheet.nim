## Copyright (c) 2026 nimbase (MIT, see LICENSE at repo root).
## Portions derived from excelize (https://github.com/qax-os/excelize,
## commit 0434413, 2026-09-18): Copyright (c) 2016-2026 The excelize
## Authors, Copyright (c) 2011-2017 Geoffrey J. Teale, BSD-3-Clause.
## SPDX-License-Identifier: MIT AND BSD-3-Clause
##
## Worksheet part: lazy per-sheet parse plus the Phase A getters.
## Ports of excelize `workSheetReader`, `GetSheetList`, `GetSheetMap`,
## `GetRows`, `GetCols`, `GetCellValue` (raw), `GetCellType`,
## `GetCellFormula`, and `xlsxC.getValueFrom` (raw branch).

proc parseCell(cNode: XmlNode, posCol, posRow: int): Cell =
  ## One `c` element. Positional fallbacks (`posCol/posRow`) apply when
  ## `r` is absent; both are validated against the SpreadsheetML limits.
  var (col, row) = (posCol, posRow)
  let r = optAttr(cNode, "r")
  if r != "":
    (col, row) = splitCellRef(r)
  if col < 1 or col > XlsxMaxCols:
    raise newException(XlsxError, "column out of range in sheet")
  if row < 1 or row > XlsxMaxRows:
    raise newException(XlsxError, "row out of range in sheet")
  result = Cell(col: col, row: row,
    styleIdx: intAttr(cNode, "s", 0),
    cellType: cellTypeOf(optAttr(cNode, "t")))
  for kid in childElemsL(cNode, "v"): result.raw.add childText(kid)
  let fNode = firstChildL(cNode, "f")
  if fNode != nil:
    result.hasFormula = true
    var si = -1
    let siRaw = optAttr(fNode, "si")
    if siRaw != "":
      try: si = parseInt(siRaw)
      except ValueError:
        raise newException(XlsxError,
          "bad shared-formula index: " & siRaw)
    result.formula = CellFormula(content: childText(fNode),
      ftype: optAttr(fNode, "t"), si: si, `ref`: optAttr(fNode, "ref"),
      dt2d: boolAttr(fNode, "dt2D"), dtr: boolAttr(fNode, "dtr"),
      r1: optAttr(fNode, "r1"), r2: optAttr(fNode, "r2"))
  let isNode = firstChildL(cNode, "is")
  if isNode != nil:
    result.inlineText = siText(isNode)
    result.isNode = isNode

proc parseMergeBounds(refStr, part: string): tuple[firstCol, firstRow,
    lastCol, lastRow: int] =
  ## Normalize `A1:B2`, `$A$1:$B$2`, reversed ranges, and single cells.
  ## Bounds stay inside the SpreadsheetML grid; invalid ranges raise.
  let ends = refStr.split(':')
  if ends.len < 1 or ends.len > 2:
    raise newException(XlsxError, "bad merge range in " & part & ": " &
      refStr)
  let last = if ends.len == 2: ends[1] else: ends[0]
  let (startCol, startRow) =
    try: splitCellRef(ends[0])
    except XlsxError as e:
      raise newException(XlsxError, "bad merge range in " & part & ": " &
        refStr & " (" & e.msg & ")")
  let (endCol, endRow) =
    try: splitCellRef(last)
    except XlsxError as e:
      raise newException(XlsxError, "bad merge range in " & part & ": " &
        refStr & " (" & e.msg & ")")
  (min(startCol, endCol), min(startRow, endRow),
    max(startCol, endCol), max(startRow, endRow))

proc mergeAnchor(s: XlsxSheet, m: XlsxMerge,
    prior: seq[XlsxMerge] = @[]): tuple[found: bool, cell: Cell] =
  ## Stored cell supplying a merged range's value. Excel keeps the value in
  ## the top-left cell, but malformed files may store it elsewhere, so scan
  ## the range in row-major order rather than assuming the first corner.
  ## Cells already claimed by an earlier overlapping merge are skipped, so
  ## file order decides overlaps.
  for r in s.rows:
    if r.r < m.firstRow or r.r > m.lastRow: continue
    for c in r.cells:
      if c.col < m.firstCol or c.col > m.lastCol: continue
      var claimed = false
      for p in prior:
        if c.col >= p.firstCol and c.col <= p.lastCol and
            r.r >= p.firstRow and r.r <= p.lastRow:
          claimed = true
          break
      if claimed: continue
      if c.raw != "" or c.inlineText != "" or c.hasFormula:
        return (true, c)
  (false, Cell())

proc reqIntAttr(node: XmlNode, name, part, what: string): int =
  ## Required integer attribute. Unlike `intAttr`, malformed values raise
  ## instead of falling back to a default.
  let raw = optAttr(node, name)
  if raw == "":
    raise newException(XlsxError, "missing " & what & " in " & part)
  try: parseInt(raw)
  except ValueError:
    raise newException(XlsxError, "bad " & what & " in " & part & ": " & raw)

proc optFloatAttr(node: XmlNode, name: string): tuple[present: bool,
    value: float] =
  ## Optional floating-point attribute. Malformed values raise; absent
  ## values are reported rather than defaulted.
  let raw = optAttr(node, name)
  if raw == "": return (false, 0.0)
  try: (true, parseFloat(raw))
  except ValueError:
    raise newException(ValueError, "bad " & name & " attribute: " & raw)

proc optIntAttr(node: XmlNode, name: string): tuple[present: bool,
    value: int] =
  ## Optional integer attribute with the same malformed-value behavior.
  let raw = optAttr(node, name)
  if raw == "": return (false, 0)
  try: (true, parseInt(raw))
  except ValueError:
    raise newException(ValueError, "bad " & name & " attribute: " & raw)

proc parseCol(colNode: XmlNode, part: string): XlsxCol =
  ## One `<col>` range. Overlapping file entries are preserved; getters
  ## apply last-wins semantics.
  let min = reqIntAttr(colNode, "min", part, "column min")
  let max = reqIntAttr(colNode, "max", part, "column max")
  if min < 1 or max < 1 or min > XlsxMaxCols or max > XlsxMaxCols:
    raise newException(XlsxError, "column range out of range in " & part &
      ": " & $min & "-" & $max)
  if min > max:
    raise newException(XlsxError, "bad column range in " & part & ": " &
      $min & "-" & $max)
  let (hasWidth, width) =
    try: optFloatAttr(colNode, "width")
    except ValueError as e:
      raise newException(XlsxError, e.msg & " in " & part)
  let (hasOutline, outline) =
    try: optIntAttr(colNode, "outlineLevel")
    except ValueError as e:
      raise newException(XlsxError, e.msg & " in " & part)
  if hasOutline and (outline < 0 or outline > 7):
    raise newException(XlsxError, "bad outlineLevel in " & part & ": " &
      $outline)
  let (hasStyleVal, styleVal) =
    try: optIntAttr(colNode, "style")
    except ValueError as e:
      raise newException(XlsxError, e.msg & " in " & part)
  XlsxCol(min: min, max: max, width: width, hasWidth: hasWidth,
    hidden: boolAttr(colNode, "hidden"),
    bestFit: boolAttr(colNode, "bestFit"),
    customWidth: boolAttr(colNode, "customWidth"),
    outlineLevel: if hasOutline: outline else: 0,
    collapsed: boolAttr(colNode, "collapsed"),
    styleIdx: styleVal, hasStyle: hasStyleVal,
    phonetic: boolAttr(colNode, "phonetic"))

proc parseSheetFormatPr(formatNode: XmlNode,
    part: string): XlsxSheetFormatPr =
  ## Full `<sheetFormatPr>` record (excelize `xlsxSheetFormatPr`).
  ## Width/height attrs keep presence flags; malformed values raise.
  if formatNode == nil: return
  let (hasDefW, defW) =
    try: optFloatAttr(formatNode, "defaultColWidth")
    except ValueError as e:
      raise newException(XlsxError, e.msg & " in " & part)
  let (hasBase, base) =
    try: optIntAttr(formatNode, "baseColWidth")
    except ValueError as e:
      raise newException(XlsxError, e.msg & " in " & part)
  let (hasDefH, defH) =
    try: optFloatAttr(formatNode, "defaultRowHeight")
    except ValueError as e:
      raise newException(XlsxError, e.msg & " in " & part)
  let (hasOlR, olR) =
    try: optIntAttr(formatNode, "outlineLevelRow")
    except ValueError as e:
      raise newException(XlsxError, e.msg & " in " & part)
  let (hasOlC, olC) =
    try: optIntAttr(formatNode, "outlineLevelCol")
    except ValueError as e:
      raise newException(XlsxError, e.msg & " in " & part)
  discard (hasOlR, hasOlC)
  result.hasDefaultColWidth = hasDefW
  result.defaultColWidth = defW
  result.hasBaseColWidth = hasBase
  result.baseColWidth = base
  result.hasDefaultRowHeight = hasDefH
  result.defaultRowHeight = defH
  result.customHeight = boolAttr(formatNode, "customHeight")
  result.zeroHeight = boolAttr(formatNode, "zeroHeight")
  result.thickTop = boolAttr(formatNode, "thickTop")
  result.thickBottom = boolAttr(formatNode, "thickBottom")
  result.outlineLevelRow = olR
  result.outlineLevelCol = olC

proc sheetRelsPath(part: string): string =
  ## `xl/worksheets/sheet1.xml` -> `xl/worksheets/_rels/sheet1.xml.rels`.
  let slash = part.rfind('/')
  if slash < 0: "_rels/" & part & ".rels"
  else: part[0 .. slash] & "_rels/" & part[slash + 1 .. ^1] & ".rels"

proc hyperlinkTarget(f: XlsxFile, part, rid: string): string =
  ## External hyperlink target resolved through the sheet's relationships.
  ## The target is returned verbatim: package-path resolution is for package
  ## parts, not absolute URLs. Missing rels or an unresolvable ID yields an
  ## empty target because a dangling link is not fatal to the workbook.
  let relsNode = readXmlPart(f, sheetRelsPath(part))
  if relsNode == nil: return ""
  for r in readRels(relsNode):
    if r.id == rid:
      if r.relType.endsWith("/hyperlink"): return r.target
      return ""
  ""

proc parseCfvos(n: XmlNode): seq[XlsxCfvo] =
  ## `cfvo` threshold children of a colorScale/dataBar/iconSet node.
  for cv in childElemsL(n, "cfvo"):
    result.add XlsxCfvo(voType: optAttr(cv, "type"),
      val: optAttr(cv, "val"))

proc parseCfRule(f: XlsxFile, n: XmlNode): XlsxCfRule =
  ## One `cfRule` element (excelize `xlsxCfRule` parity). Unknown rule
  ## types keep the generic fields; type-specific children parse for
  ## colorScale/dataBar/iconSet.
  result.cfType = optAttr(n, "type")
  result.priority = intAttr(n, "priority", 0)
  result.dxfId = optId(n, "dxfId")
  result.stopIfTrue = boolAttr(n, "stopIfTrue")
  result.aboveAverage = boolAttr(n, "aboveAverage")
  result.percent = boolAttr(n, "percent")
  result.bottom = boolAttr(n, "bottom")
  result.equalAverage = boolAttr(n, "equalAverage")
  result.operator = optAttr(n, "operator")
  result.text = optAttr(n, "text")
  result.timePeriod = optAttr(n, "timePeriod")
  let rankS = optAttr(n, "rank")
  if rankS != "":
    result.hasRank = true
    try: result.rank = parseInt(rankS)
    except ValueError:
      raise newException(XlsxError, "bad cfRule rank: " & rankS)
  for fn in childElemsL(n, "formula"):
    result.formulas.add childText(fn)
  let cs = firstChildL(n, "colorScale")
  if cs != nil:
    result.cfvos = parseCfvos(cs)
    for c in childElemsL(cs, "color"):
      result.colors.add parseColorSpec(c)
  let db = firstChildL(n, "dataBar")
  if db != nil:
    result.cfvos = parseCfvos(db)
    result.dataBarMinLength = intAttr(db, "minLength", 0)
    result.dataBarMaxLength = intAttr(db, "maxLength", 0)
    let cn = firstChildL(db, "color")
    if cn != nil:
      result.hasColor = true
      result.color = parseColorSpec(cn)
    let nc = firstChildL(db, "negativeColor")
    if nc != nil:
      result.hasNegativeColor = true
      result.negativeColor = parseColorSpec(nc)
    let sv = optAttr(db, "showValue")
    if sv != "":
      result.hasShowValue = true
      result.showValue = sv in ["1", "true", "on"]
  let ic = firstChildL(n, "iconSet")
  if ic != nil:
    result.iconSet = optAttr(ic, "iconSet")
    result.cfvos = parseCfvos(ic)
    result.reverseIcons = boolAttr(ic, "reverse")
    let pct = optAttr(ic, "percent")
    if pct != "":
      result.percent = pct in ["1", "true", "on"]
    let sv = optAttr(ic, "showValue")
    if sv != "":
      result.hasShowValue = true
      result.showValue = sv in ["1", "true", "on"]

proc parseDataValidation(n: XmlNode): XlsxDataValidation =
  ## One `dataValidation` element (excelize `xlsxDataValidation`).
  result.sqref = optAttr(n, "sqref")
  result.dvType = optAttr(n, "type")
  result.operator = optAttr(n, "operator")
  result.allowBlank = boolAttr(n, "allowBlank")
  result.showDropDown = boolAttr(n, "showDropDown")
  result.showErrorMessage = boolAttr(n, "showErrorMessage")
  result.showInputMessage = boolAttr(n, "showInputMessage")
  result.errorStyle = optAttr(n, "errorStyle")
  result.errorTitle = optAttr(n, "errorTitle")
  result.error = optAttr(n, "error")
  result.promptTitle = optAttr(n, "promptTitle")
  result.prompt = optAttr(n, "prompt")
  let f1 = firstChildL(n, "formula1")
  if f1 != nil: result.formula1 = childText(f1)
  let f2 = firstChildL(n, "formula2")
  if f2 != nil: result.formula2 = childText(f2)

proc parseFilterColumn(n: XmlNode): XlsxFilterColumn =
  ## One `filterColumn` with its criteria children (excelize
  ## `xlsxFilterColumn` parity).
  result.colId = intAttr(n, "colId", 0)
  result.hiddenButton = boolAttr(n, "hiddenButton")
  result.showButton = boolAttr(n, "showButton")
  let cf = firstChildL(n, "customFilters")
  if cf != nil:
    result.hasCustomFilters = true
    result.customFilters.andJoin = boolAttr(cf, "and")
    for fnode in childElemsL(cf, "customFilter"):
      result.customFilters.filters.add XlsxCustomFilter(
        operator: optAttr(fnode, "operator"), val: optAttr(fnode, "val"))
  let fl = firstChildL(n, "filters")
  if fl != nil:
    result.hasFilters = true
    result.filters.blank = boolAttr(fl, "blank")
    result.filters.calendarType = optAttr(fl, "calendarType")
    for fnode in childElemsL(fl, "filter"):
      result.filters.filters.add XlsxFilterItem(val: optAttr(fnode, "val"))
    for dnode in childElemsL(fl, "dateGroupItem"):
      result.filters.dateGroupItems.add XlsxDateGroupItem(
        dateTimeGrouping: optAttr(dnode, "dateTimeGrouping"),
        day: intAttr(dnode, "day", 0), hour: intAttr(dnode, "hour", 0),
        minute: intAttr(dnode, "minute", 0),
        month: intAttr(dnode, "month", 0),
        second: intAttr(dnode, "second", 0),
        year: intAttr(dnode, "year", 0))
  let colorNode = firstChildL(n, "colorFilter")
  if colorNode != nil:
    result.hasColorFilter = true
    result.colorFilter.cellColor = boolAttr(colorNode, "cellColor")
    result.colorFilter.dxfId = intAttr(colorNode, "dxfId", 0)
  let dynNode = firstChildL(n, "dynamicFilter")
  if dynNode != nil:
    result.hasDynamicFilter = true
    result.dynamicFilter.filterType = optAttr(dynNode, "type")
    result.dynamicFilter.val = floatAttr(dynNode, "val", 0.0)
    result.dynamicFilter.valIso = optAttr(dynNode, "valIso")
    result.dynamicFilter.maxValIso = optAttr(dynNode, "maxValIso")
  let iconNode = firstChildL(n, "iconFilter")
  if iconNode != nil:
    result.hasIconFilter = true
    result.iconFilter.iconId = intAttr(iconNode, "iconId", 0)
    result.iconFilter.iconSet = optAttr(iconNode, "iconSet")
  let topNode = firstChildL(n, "top10")
  if topNode != nil:
    result.hasTop10 = true
    result.top10.filterVal = floatAttr(topNode, "filterVal", 0.0)
    result.top10.percent = boolAttr(topNode, "percent")
    result.top10.top = boolAttr(topNode, "top")
    result.top10.val = floatAttr(topNode, "val", 0.0)

proc colorSpecFromX14Color(n: XmlNode): XlsxColorSpec =
  ## x14 sparkline color element to spec: attrs-on-element form
  ## (excelize) or DrawingML child form (`a:srgbClr`/`a:schemeClr`).
  if n == nil: return XlsxColorSpec()
  if optAttr(n, "rgb") != "" or optAttr(n, "theme") != "" or
      optAttr(n, "indexed") != "" or optAttr(n, "auto") != "":
    return parseColorSpec(n)
  let srgb = firstChildL(n, "srgbClr")
  if srgb != nil:
    return XlsxColorSpec(kind: "rgb", rgb: optAttr(srgb, "val"))
  let scheme = firstChildL(n, "schemeClr")
  if scheme == nil: return XlsxColorSpec()
  var spec = XlsxColorSpec(kind: "theme")
  case optAttr(scheme, "val")
  of "lt1": spec.theme = 0
  of "dk1": spec.theme = 1
  of "lt2": spec.theme = 2
  of "dk2": spec.theme = 3
  of "accent1": spec.theme = 4
  of "accent2": spec.theme = 5
  of "accent3": spec.theme = 6
  of "accent4": spec.theme = 7
  of "accent5": spec.theme = 8
  of "accent6": spec.theme = 9
  else: return XlsxColorSpec()
  let lumOff = firstChildL(scheme, "lumOff")
  let lumMod = firstChildL(scheme, "lumMod")
  if lumOff != nil:
    spec.tint = floatAttr(lumOff, "val", 0.0) / 100000.0
  elif lumMod != nil:
    spec.tint = floatAttr(lumMod, "val", 100000.0) / 100000.0 - 1.0
  spec

proc parseSheet(f: XlsxFile, name: string): XlsxSheet =
  ## Parse and cache one sheet. Chartsheets (non-`worksheet` roots) fail
  ## loudly; chartsheet support is a later phase.
  let part = sheetPart(f, name)
  let root = readXmlPart(f, part)
  if root == nil:
    raise newException(XlsxError, "sheet part missing: " & part)
  if localName(root.tag) != "worksheet":
    raise newException(XlsxError,
      part & " root is <" & root.tag & ">, want <worksheet>")
  result = XlsxSheet(name: name, sheetId: f.sheetIds.getOrDefault(name),
    kind: "worksheet",
    state: f.sheetStates.getOrDefault(name), part: part, parsed: true)
  let dim = firstChildL(root, "dimension")
  if dim != nil: result.dimension = optAttr(dim, "ref")
  let pr = firstChildL(root, "sheetPr")
  result.hasPr = pr != nil
  if pr != nil:
    result.pr.syncHorizontal = boolAttr(pr, "syncHorizontal")
    result.pr.syncVertical = boolAttr(pr, "syncVertical")
    result.pr.syncRef = optAttr(pr, "syncRef")
    result.pr.transitionEvaluation = boolAttr(pr, "transitionEvaluation")
    result.pr.transitionEntry = boolAttr(pr, "transitionEntry")
    let (hPub, vPub) = optApply(pr, "published")
    result.pr.hasPublished = hPub
    result.pr.published = vPub
    result.pr.codeName = optAttr(pr, "codeName")
    result.codeName = result.pr.codeName
    result.pr.filterMode = boolAttr(pr, "filterMode")
    let (hEfc, vEfc) = optApply(pr, "enableFormatConditionsCalculation")
    result.pr.hasEnableFormatConditionsCalculation = hEfc
    result.pr.enableFormatConditionsCalculation = vEfc
    let tabNode = firstChildL(pr, "tabColor")
    if tabNode != nil:
      result.pr.hasTabColor = true
      result.pr.tabColor = resolveColor(f, tabNode)
      result.pr.tabColorSpec = parseColorSpec(tabNode)
    let olNode = firstChildL(pr, "outlinePr")
    if olNode != nil:
      result.pr.hasOutlinePr = true
      let (h1, v1) = optApply(olNode, "applyStyles")
      result.pr.outlinePr.hasApplyStyles = h1
      result.pr.outlinePr.applyStyles = v1
      let (h2, v2) = optApply(olNode, "summaryBelow")
      result.pr.outlinePr.hasSummaryBelow = h2
      result.pr.outlinePr.summaryBelow = v2
      let (h3, v3) = optApply(olNode, "summaryRight")
      result.pr.outlinePr.hasSummaryRight = h3
      result.pr.outlinePr.summaryRight = v3
      let (h4, v4) = optApply(olNode, "showOutlineSymbols")
      result.pr.outlinePr.hasShowOutlineSymbols = h4
      result.pr.outlinePr.showOutlineSymbols = v4
    let psNode = firstChildL(pr, "pageSetUpPr")
    if psNode != nil:
      result.pr.hasPageSetUpPr = true
      result.pr.pageSetUpPr.autoPageBreaks = boolAttr(psNode,
        "autoPageBreaks")
      result.pr.pageSetUpPr.fitToPage = boolAttr(psNode, "fitToPage")
  let viewsNode = firstChildL(root, "sheetViews")
  if viewsNode != nil:
    for vn in childElemsL(viewsNode, "sheetView"):
      var view = XlsxSheetView(
        windowProtection: boolAttr(vn, "windowProtection"),
        showFormulas: boolAttr(vn, "showFormulas"),
        rightToLeft: boolAttr(vn, "rightToLeft"),
        tabSelected: boolAttr(vn, "tabSelected"),
        showOutlineSymbols: boolAttr(vn, "showOutlineSymbols"),
        view: optAttr(vn, "view"), topLeftCell: optAttr(vn, "topLeftCell"),
        colorId: intAttr(vn, "colorId", 0),
        zoomScale: floatAttr(vn, "zoomScale", 0.0),
        zoomScaleNormal: floatAttr(vn, "zoomScaleNormal", 0.0),
        zoomScalePageLayoutView: floatAttr(vn, "zoomScalePageLayoutView",
          0.0),
        zoomScaleSheetLayoutView: floatAttr(vn, "zoomScaleSheetLayoutView",
          0.0),
        workbookViewId: intAttr(vn, "workbookViewId", 0))
      let (ha, va) = optApply(vn, "showGridLines")
      view.hasShowGridLines = ha
      view.showGridLines = va
      let (hb, vb) = optApply(vn, "showRowColHeaders")
      view.hasShowRowColHeaders = hb
      view.showRowColHeaders = vb
      let (hc, vc) = optApply(vn, "showZeros")
      view.hasShowZeros = hc
      view.showZeros = vc
      let (hd, vd) = optApply(vn, "showRuler")
      view.hasShowRuler = hd
      view.showRuler = vd
      let (he, ve) = optApply(vn, "showWhiteSpace")
      view.hasShowWhiteSpace = he
      view.showWhiteSpace = ve
      let (hf, vf) = optApply(vn, "defaultGridColor")
      view.hasDefaultGridColor = hf
      view.defaultGridColor = vf
      let paneNode = firstChildL(vn, "pane")
      if paneNode != nil:
        view.hasPane = true
        view.pane = XlsxPane(
          xSplit: floatAttr(paneNode, "xSplit", 0.0),
          ySplit: floatAttr(paneNode, "ySplit", 0.0),
          topLeftCell: optAttr(paneNode, "topLeftCell"),
          activePane: optAttr(paneNode, "activePane"),
          state: optAttr(paneNode, "state"))
      for sn in childElemsL(vn, "selection"):
        let (hasId, idVal) =
          try: optIntAttr(sn, "activeCellId")
          except ValueError as e:
            raise newException(XlsxError, e.msg & " in " & part)
        view.selections.add XlsxSelection(pane: optAttr(sn, "pane"),
          activeCell: optAttr(sn, "activeCell"),
          activeCellId: idVal, hasActiveCellId: hasId,
          sqref: optAttr(sn, "sqref"))
      result.views.add view
  let data = firstChildL(root, "sheetData")
  if data != nil:
    var posRow = 0
    for rNode in childElemsL(data, "row"):
      var rn = intAttr(rNode, "r", 0)
      if rn <= 0:
        rn = posRow + 1 # absent r: positional (excelize parity)
      if rn < 1 or rn > XlsxMaxRows:
        raise newException(XlsxError, "row out of range in sheet")
      posRow = rn
      var row = XlsxRow(r: rn, hidden: boolAttr(rNode, "hidden"),
        height: floatAttr(rNode, "ht", -1.0),
        styleIdx: intAttr(rNode, "s", -1),
        customFormat: boolAttr(rNode, "customFormat"),
        spans: optAttr(rNode, "spans"),
        customHeight: boolAttr(rNode, "customHeight"),
        outlineLevel: intAttr(rNode, "outlineLevel", -1),
        collapsed: boolAttr(rNode, "collapsed"),
        thickTop: boolAttr(rNode, "thickTop"),
        thickBot: boolAttr(rNode, "thickBot"),
        ph: boolAttr(rNode, "ph"))
      var posCol = 0
      for cNode in childElemsL(rNode, "c"):
        posCol += 1
        let c = parseCell(cNode, posCol, rn)
        posCol = c.col # explicit r jumps the running position
        row.cells.add c
      result.rows.add row
  let formatNode = firstChildL(root, "sheetFormatPr")
  result.formatPr = parseSheetFormatPr(formatNode, part)
  result.hasDefaultColWidth = result.formatPr.hasDefaultColWidth
  result.defaultColWidth = result.formatPr.defaultColWidth
  result.hasBaseColWidth = result.formatPr.hasBaseColWidth
  result.baseColWidth = result.formatPr.baseColWidth
  let colsNode = firstChildL(root, "cols")
  if colsNode != nil:
    for colNode in childElemsL(colsNode, "col"):
      result.cols.add parseCol(colNode, part)
  let mcNode = firstChildL(root, "mergeCells")
  if mcNode != nil:
    for kid in childElemsL(mcNode, "mergeCell"):
      let refStr = optAttr(kid, "ref")
      if refStr == "":
        raise newException(XlsxError, "merge cell without ref in " & part)
      let (firstCol, firstRow, lastCol, lastRow) =
        parseMergeBounds(refStr, part)
      result.merges.add XlsxMerge(`ref`: refStr, firstRow: firstRow,
        lastRow: lastRow, firstCol: firstCol, lastCol: lastCol)
    for i in 0 ..< result.merges.len:
      let (hasAnchor, anchor) = mergeAnchor(result, result.merges[i],
        result.merges[0 ..< i])
      if hasAnchor:
        result.merges[i].anchorRow = anchor.row
        result.merges[i].anchorCol = anchor.col
  let linksNode = firstChildL(root, "hyperlinks")
  if linksNode != nil:
    for linkNode in childElemsL(linksNode, "hyperlink"):
      let refStr = optAttr(linkNode, "ref")
      if refStr == "":
        raise newException(XlsxError, "hyperlink without ref in " & part)
      discard parseMergeBounds(refStr, part)
      let rid = optAttr(linkNode, "r:id")
      var target = ""
      if rid != "": target = hyperlinkTarget(f, part, rid)
      result.hyperlinks.add XlsxHyperlink(cell: refStr, target: target,
        location: optAttr(linkNode, "location"),
        display: optAttr(linkNode, "display"),
        tooltip: optAttr(linkNode, "tooltip"))
  for cfNode in childElemsL(root, "conditionalFormatting"):
    let sqref = optAttr(cfNode, "sqref")
    if sqref == "":
      raise newException(XlsxError,
        "conditional formatting without sqref in " & part)
    var cfBlock = XlsxConditionalFormatting(sqref: sqref)
    for ruleNode in childElemsL(cfNode, "cfRule"):
      cfBlock.rules.add parseCfRule(f, ruleNode)
    result.conditionalFormats.add cfBlock
  let dvsNode = firstChildL(root, "dataValidations")
  if dvsNode != nil:
    for dvNode in childElemsL(dvsNode, "dataValidation"):
      result.dataValidations.add parseDataValidation(dvNode)
  let poNode = firstChildL(root, "printOptions")
  result.hasPrintOptions = poNode != nil
  if poNode != nil:
    result.printOptions.gridLines = boolAttr(poNode, "gridLines")
    result.printOptions.gridLinesSet = boolAttr(poNode, "gridLinesSet")
    result.printOptions.headings = boolAttr(poNode, "headings")
    result.printOptions.horizontalCentered = boolAttr(poNode,
      "horizontalCentered")
    result.printOptions.verticalCentered = boolAttr(poNode,
      "verticalCentered")
  let pmNode = firstChildL(root, "pageMargins")
  result.hasPageMargins = pmNode != nil
  if pmNode != nil:
    result.pageMargins.left = floatAttr(pmNode, "left", 0.0)
    result.pageMargins.right = floatAttr(pmNode, "right", 0.0)
    result.pageMargins.top = floatAttr(pmNode, "top", 0.0)
    result.pageMargins.bottom = floatAttr(pmNode, "bottom", 0.0)
    result.pageMargins.header = floatAttr(pmNode, "header", 0.0)
    result.pageMargins.footer = floatAttr(pmNode, "footer", 0.0)
  let psNode = firstChildL(root, "pageSetup")
  result.hasPageSetup = psNode != nil
  if psNode != nil:
    result.pageSetup.blackAndWhite = boolAttr(psNode, "blackAndWhite")
    result.pageSetup.cellComments = optAttr(psNode, "cellComments")
    result.pageSetup.copies = intAttr(psNode, "copies", 0)
    result.pageSetup.draft = boolAttr(psNode, "draft")
    result.pageSetup.errors = optAttr(psNode, "errors")
    result.pageSetup.firstPageNumber = optAttr(psNode, "firstPageNumber")
    let (hFh, fH) =
      try: optIntAttr(psNode, "fitToHeight")
      except ValueError as e:
        raise newException(XlsxError, e.msg & " in " & part)
    result.pageSetup.hasFitToHeight = hFh
    result.pageSetup.fitToHeight = fH
    let (hFw, fW) =
      try: optIntAttr(psNode, "fitToWidth")
      except ValueError as e:
        raise newException(XlsxError, e.msg & " in " & part)
    result.pageSetup.hasFitToWidth = hFw
    result.pageSetup.fitToWidth = fW
    result.pageSetup.horizontalDpi = optAttr(psNode, "horizontalDpi")
    result.pageSetup.rid = optAttr(psNode, "r:id")
    result.pageSetup.orientation = optAttr(psNode, "orientation")
    result.pageSetup.pageOrder = optAttr(psNode, "pageOrder")
    result.pageSetup.paperHeight = optAttr(psNode, "paperHeight")
    let (hPs, pS) =
      try: optIntAttr(psNode, "paperSize")
      except ValueError as e:
        raise newException(XlsxError, e.msg & " in " & part)
    result.pageSetup.hasPaperSize = hPs
    result.pageSetup.paperSize = pS
    result.pageSetup.paperWidth = optAttr(psNode, "paperWidth")
    result.pageSetup.scale = intAttr(psNode, "scale", 0)
    result.pageSetup.useFirstPageNumber = boolAttr(psNode,
      "useFirstPageNumber")
    result.pageSetup.usePrinterDefaults = boolAttr(psNode,
      "usePrinterDefaults")
    result.pageSetup.verticalDpi = optAttr(psNode, "verticalDpi")
  let hfNode = firstChildL(root, "headerFooter")
  result.hasHeaderFooter = hfNode != nil
  if hfNode != nil:
    result.headerFooter.differentOddEven = boolAttr(hfNode,
      "differentOddEven")
    result.headerFooter.differentFirst = boolAttr(hfNode, "differentFirst")
    let (hSwd, vSwd) = optApply(hfNode, "scaleWithDoc")
    result.headerFooter.hasScaleWithDoc = hSwd
    result.headerFooter.scaleWithDoc = vSwd
    let (hAwm, vAwm) = optApply(hfNode, "alignWithMargins")
    result.headerFooter.hasAlignWithMargins = hAwm
    result.headerFooter.alignWithMargins = vAwm
    let oddH = firstChildL(hfNode, "oddHeader")
    if oddH != nil: result.headerFooter.oddHeader = childText(oddH)
    let oddF = firstChildL(hfNode, "oddFooter")
    if oddF != nil: result.headerFooter.oddFooter = childText(oddF)
    let evenH = firstChildL(hfNode, "evenHeader")
    if evenH != nil: result.headerFooter.evenHeader = childText(evenH)
    let evenF = firstChildL(hfNode, "evenFooter")
    if evenF != nil: result.headerFooter.evenFooter = childText(evenF)
    let firstH = firstChildL(hfNode, "firstHeader")
    if firstH != nil: result.headerFooter.firstHeader = childText(firstH)
    let firstF = firstChildL(hfNode, "firstFooter")
    if firstF != nil: result.headerFooter.firstFooter = childText(firstF)
  for (nodeName, isRow) in [("rowBreaks", true), ("colBreaks", false)]:
    let brNode = firstChildL(root, nodeName)
    if brNode == nil: continue
    var breaks = XlsxBreaks(
      manualBreakCount: intAttr(brNode, "manualBreakCount", 0))
    for bn in childElemsL(brNode, "brk"):
      breaks.brks.add XlsxBrk(id: intAttr(bn, "id", 0),
        min: intAttr(bn, "min", 0), max: intAttr(bn, "max", 0),
        man: boolAttr(bn, "man"), pt: boolAttr(bn, "pt"))
    if isRow:
      result.hasRowBreaks = true
      result.rowBreaks = breaks
    else:
      result.hasColBreaks = true
      result.colBreaks = breaks
  let protNode = firstChildL(root, "sheetProtection")
  result.hasSheetProtection = protNode != nil
  if protNode != nil:
    result.sheetProtection.algorithmName = optAttr(protNode, "algorithmName")
    result.sheetProtection.password = optAttr(protNode, "password")
    result.sheetProtection.hashValue = optAttr(protNode, "hashValue")
    result.sheetProtection.saltValue = optAttr(protNode, "saltValue")
    result.sheetProtection.spinCount = intAttr(protNode, "spinCount", 0)
    result.sheetProtection.sheet = boolAttr(protNode, "sheet")
    result.sheetProtection.objects = boolAttr(protNode, "objects")
    result.sheetProtection.scenarios = boolAttr(protNode, "scenarios")
    result.sheetProtection.formatCells = boolAttr(protNode, "formatCells")
    result.sheetProtection.formatColumns = boolAttr(protNode,
      "formatColumns")
    result.sheetProtection.formatRows = boolAttr(protNode, "formatRows")
    result.sheetProtection.insertColumns = boolAttr(protNode,
      "insertColumns")
    result.sheetProtection.insertRows = boolAttr(protNode, "insertRows")
    result.sheetProtection.insertHyperlinks = boolAttr(protNode,
      "insertHyperlinks")
    result.sheetProtection.deleteColumns = boolAttr(protNode,
      "deleteColumns")
    result.sheetProtection.deleteRows = boolAttr(protNode, "deleteRows")
    result.sheetProtection.selectLockedCells = boolAttr(protNode,
      "selectLockedCells")
    result.sheetProtection.sort = boolAttr(protNode, "sort")
    result.sheetProtection.autoFilter = boolAttr(protNode, "autoFilter")
    result.sheetProtection.pivotTables = boolAttr(protNode, "pivotTables")
    result.sheetProtection.selectUnlockedCells = boolAttr(protNode,
      "selectUnlockedCells")
  let afNode = firstChildL(root, "autoFilter")
  result.hasAutoFilter = afNode != nil
  if afNode != nil:
    result.autoFilter.`ref` = optAttr(afNode, "ref")
    for cn in childElemsL(afNode, "filterColumn"):
      result.autoFilter.columns.add parseFilterColumn(cn)
  let ssNode = firstChildL(root, "sortState")
  result.hasSortState = ssNode != nil
  if ssNode != nil:
    result.sortState.columnSort = boolAttr(ssNode, "columnSort")
    result.sortState.caseSensitive = boolAttr(ssNode, "caseSensitive")
    result.sortState.sortMethod = optAttr(ssNode, "sortMethod")
    result.sortState.`ref` = optAttr(ssNode, "ref")
    for child in ssNode.children:
      if child.kind == xnElement:
        result.sortState.conditionsXml.add toXml(child)
  let ppNode = firstChildL(root, "phoneticPr")
  result.hasPhoneticPr = ppNode != nil
  if ppNode != nil:
    result.phoneticPr.alignment = optAttr(ppNode, "alignment")
    let (hasFid, fid) =
      try: optIntAttr(ppNode, "fontId")
      except ValueError as e:
        raise newException(XlsxError, e.msg & " in " & part)
    result.phoneticPr.hasFontId = hasFid
    result.phoneticPr.fontId = fid
    result.phoneticPr.phoneticType = optAttr(ppNode, "type")
  let ieNode = firstChildL(root, "ignoredErrors")
  result.hasIgnoredErrors = ieNode != nil
  if ieNode != nil:
    for en in childElemsL(ieNode, "ignoredError"):
      result.ignoredErrors.add XlsxIgnoredError(
        sqref: optAttr(en, "sqref"),
        evalError: boolAttr(en, "evalError"),
        twoDigitTextYear: boolAttr(en, "twoDigitTextYear"),
        numberStoredAsText: boolAttr(en, "numberStoredAsText"),
        formula: boolAttr(en, "formula"),
        formulaRange: boolAttr(en, "formulaRange"),
        unlockedFormula: boolAttr(en, "unlockedFormula"),
        emptyCellReference: boolAttr(en, "emptyCellReference"),
        listDataValidation: boolAttr(en, "listDataValidation"),
        calculatedColumn: boolAttr(en, "calculatedColumn"))
  result.drawingRid = optAttr(firstChildL(root, "drawing"), "r:id")
  result.legacyDrawingRid = optAttr(firstChildL(root, "legacyDrawing"),
    "r:id")
  result.legacyDrawingHfRid = optAttr(firstChildL(root, "legacyDrawingHF"),
    "r:id")
  result.pictureRid = optAttr(firstChildL(root, "picture"), "r:id")
  let tpNode = firstChildL(root, "tableParts")
  result.hasTableParts = tpNode != nil
  if tpNode != nil:
    for tp in childElemsL(tpNode, "tablePart"):
      result.tableParts.add optAttr(tp, "r:id")
  for slot in ["sheetCalcPr", "protectedRanges", "scenarios",
      "dataConsolidate", "customSheetViews", "customSheetProps",
      "cellWatches", "smartTags", "oleObjects", "controls",
      "webPublishItems", "AlternateContent", "drawingHF", "extLst"]:
    let slotNode = firstChildL(root, slot)
    if slotNode != nil:
      result.preserved.add XlsxPreservedElement(tag: slot,
        xml: toXml(slotNode))
  let extLstNode = firstChildL(root, "extLst")
  if extLstNode != nil:
    for ext in childElemsL(extLstNode, "ext"):
      if optAttr(ext, "uri") != "{05C77245-D1A6-4052-BA90-BEAB8FBC5F6F}":
        continue
      let groupsNode = firstChildL(ext, "sparklineGroups")
      if groupsNode == nil: continue
      for gn in childElemsL(groupsNode, "sparklineGroup"):
        var g = XlsxSparklineGroup(
          sparkType: optAttr(gn, "type"),
          lineWeight: floatAttr(gn, "lineWeight", 0.0),
          dateAxis: boolAttr(gn, "dateAxis"),
          displayEmptyCellsAs: optAttr(gn, "displayEmptyCellsAs"),
          markers: boolAttr(gn, "markers"), high: boolAttr(gn, "high"),
          low: boolAttr(gn, "low"), first: boolAttr(gn, "first"),
          last: boolAttr(gn, "last"), negative: boolAttr(gn, "negative"),
          displayXAxis: boolAttr(gn, "displayXAxis"),
          displayHidden: boolAttr(gn, "displayHidden"),
          minAxisType: optAttr(gn, "minAxisType"),
          maxAxisType: optAttr(gn, "maxAxisType"),
          rightToLeft: boolAttr(gn, "rightToLeft"))
        if optAttr(gn, "manualMax") != "":
          g.hasManualMax = true
          g.manualMax = floatAttr(gn, "manualMax", 0.0)
        if optAttr(gn, "manualMin") != "":
          g.hasManualMin = true
          g.manualMin = floatAttr(gn, "manualMin", 0.0)
        g.seriesColor = colorSpecFromX14Color(
          firstChildL(gn, "colorSeries"))
        g.negativeColor = colorSpecFromX14Color(
          firstChildL(gn, "colorNegative"))
        g.axisColor = colorSpecFromX14Color(firstChildL(gn, "colorAxis"))
        g.markersColor = colorSpecFromX14Color(
          firstChildL(gn, "colorMarkers"))
        g.firstColor = colorSpecFromX14Color(firstChildL(gn, "colorFirst"))
        g.lastColor = colorSpecFromX14Color(firstChildL(gn, "colorLast"))
        g.highColor = colorSpecFromX14Color(firstChildL(gn, "colorHigh"))
        g.lowColor = colorSpecFromX14Color(firstChildL(gn, "colorLow"))
        let daNode = firstChildL(gn, "dateAxis")
        if daNode != nil:
          g.dateRef = childText(firstChildL(daNode, "f"))
        let slNode = firstChildL(gn, "sparklines")
        if slNode != nil:
          for sn in childElemsL(slNode, "sparkline"):
            g.sparklines.add XlsxSparkline(
              dataRef: childText(firstChildL(sn, "f")),
              sqref: childText(firstChildL(sn, "sqref")))
        result.sparklines.add g

proc getSheet*(f: XlsxFile, name: string): XlsxSheet =
  ## Parsed sheet by (any-case) name, cached after first parse.
  let real = resolveSheetName(f, name)
  if f.sheets.hasKey(real): return f.sheets[real]
  let s = parseSheet(f, real)
  f.sheets[real] = s
  s

proc findCell*(s: XlsxSheet, col, row: int): tuple[found: bool, cell: Cell] =
  ## Linear scan (row-major). Fine for Phase A; index later if profiling
  ## demands it.
  for r in s.rows:
    if r.r != row: continue
    for c in r.cells:
      if c.col == col: return (true, c)
  (false, Cell())

proc mergeAt(s: XlsxSheet, col, row: int): tuple[found: bool, merge: XlsxMerge] =
  ## First-listed merge covering a coordinate. Overlapping declarations are
  ## malformed but occur; listing order decides instead of a crash.
  for m in s.merges:
    if col >= m.firstCol and col <= m.lastCol and
        row >= m.firstRow and row <= m.lastRow:
      return (true, m)
  (false, XlsxMerge())

proc mergedCell(s: XlsxSheet, col, row: int): tuple[
    covered: bool, cell: Cell] =
  ## Anchor cell for a merge-covered coordinate. Covered cells redirect to
  ## the recorded anchor even when they physically store another value: a
  ## stored non-anchor value is malformed, while the merge declaration is
  ## the authoritative layout.
  let (found, m) = mergeAt(s, col, row)
  if not found: return (false, Cell())
  if m.anchorCol <= 0 or m.anchorRow <= 0: return (true, Cell())
  let (hasAnchor, anchor) = findCell(s, m.anchorCol, m.anchorRow)
  if hasAnchor: (true, anchor) else: (true, Cell())

proc findSheetRow(s: XlsxSheet, row: int): tuple[found: bool, sheetRow: XlsxRow] =
  ## Exact row record. Absent rows are valid and use default geometry.
  for r in s.rows:
    if r.r == row: return (true, r)
  (false, XlsxRow())

proc findSheetCol(cols: seq[XlsxCol], col: int): tuple[found: bool,
    sheetCol: XlsxCol] =
  ## Last file-ordered `<col>` range containing the column.
  var hit = false
  var hitCol = XlsxCol()
  for c in cols:
    if col >= c.min and col <= c.max:
      hit = true
      hitCol = c
  (hit, hitCol)

proc hyperlinkCovers(link: XlsxHyperlink, col, row: int,
    part: string): bool =
  ## Stored hyperlink refs may be ranges. Covered cells report the stored
  ## reference rather than an expanded span.
  let (firstCol, firstRow, lastCol, lastRow) =
    parseMergeBounds(link.cell, part)
  col >= firstCol and col <= lastCol and row >= firstRow and row <= lastRow

# ------------------------------------------------------------------ getters

func getSheetList*(f: XlsxFile): seq[string] =
  ## All sheet names in workbook order (incl. chart/dialog sheets).
  f.sheetOrder

func getSheetMap*(f: XlsxFile): Table[int, string] =
  ## sheetId -> name for the whole workbook.
  for n in f.sheetOrder:
    result[f.sheetIds.getOrDefault(n)] = n

proc getSheetDimension*(f: XlsxFile, sheet: string): string =
  ## Stored used-range reference, `""` when absent. Malformed values raise
  ## instead of returning a partial range.
  let s = getSheet(f, sheet)
  if s.dimension == "": return ""
  discard parseMergeBounds(s.dimension, s.part)
  s.dimension

proc getRowHeight*(f: XlsxFile, sheet: string, row: int): float =
  ## Explicit row height, or `-1` when the row or height is absent. Excelize
  ## substitutes its default row height; this reader preserves absence so
  ## callers can distinguish an explicit height from a default.
  if row < 1:
    raise newException(XlsxError, "row out of range: " & $row)
  let (found, sheetRow) = findSheetRow(getSheet(f, sheet), row)
  if found: sheetRow.height else: -1.0

proc getRowVisible*(f: XlsxFile, sheet: string, row: int): bool =
  ## Whether a row is visible. Absent rows are visible; only an explicit
  ## hidden row record reports false.
  if row < 1:
    raise newException(XlsxError, "row out of range: " & $row)
  let (found, sheetRow) = findSheetRow(getSheet(f, sheet), row)
  if found: not sheetRow.hidden else: true

proc getColWidth*(f: XlsxFile, sheet: string, col: int): float =
  ## Explicit column width in one-based column index form, or `-1` when no
  ## width is set. Unlike excelize's name-based getter, this port does not
  ## substitute Excel's 8.43 default for absent widths.
  if col < 1 or col > XlsxMaxCols:
    raise newException(XlsxError, "column out of range: " & $col)
  let s = getSheet(f, sheet)
  let (found, sheetCol) = findSheetCol(s.cols, col)
  if found and sheetCol.hasWidth: return sheetCol.width
  if s.hasDefaultColWidth: return s.defaultColWidth
  if s.hasBaseColWidth: return s.baseColWidth.float
  -1.0

proc getColVisible*(f: XlsxFile, sheet: string, col: int): bool =
  ## Whether a column is visible. Absent columns are visible; overlapping
  ## `<col>` ranges use the last matching entry.
  if col < 1 or col > XlsxMaxCols:
    raise newException(XlsxError, "column out of range: " & $col)
  let (found, sheetCol) = findSheetCol(getSheet(f, sheet).cols, col)
  if found: not sheetCol.hidden else: true

proc getHyperlinks*(f: XlsxFile, sheet: string): seq[XlsxHyperlink] =
  ## Hyperlinks in file order, with external targets resolved verbatim.
  getSheet(f, sheet).hyperlinks

proc getCellHyperlink*(f: XlsxFile, sheet, cellRef: string): tuple[
    found: bool, link: XlsxHyperlink] =
  ## Hyperlink covering a cell. Range-valued links match covered cells but
  ## return the stored reference, not the span.
  let (col, row) = splitCellRef(cellRef)
  let s = getSheet(f, sheet)
  for link in s.hyperlinks:
    if hyperlinkCovers(link, col, row, s.part): return (true, link)
  (false, XlsxHyperlink())

proc getConditionalFormats*(f: XlsxFile,
    sheet: string): seq[XlsxConditionalFormatting] =
  ## Conditional formatting blocks in file order.
  getSheet(f, sheet).conditionalFormats

proc getDataValidations*(f: XlsxFile,
    sheet: string): seq[XlsxDataValidation] =
  ## Data validation rules in file order.
  getSheet(f, sheet).dataValidations

proc deepText(n: XmlNode): string =
  ## All descendant text concatenated (comment `<text>` may nest runs).
  if n == nil: return ""
  if n.kind == xnText: return n.text
  if n.kind == xnElement:
    for c in n.children:
      result.add deepText(c)

proc personsPartPath(f: XlsxFile): string =
  ## Persons part via workbook rels (`/person`), else the conventional
  ## `xl/persons/person.xml` when present, else "".
  for e in f.rels.getOrDefault("xl/workbook.xml"):
    if e.relType.endsWith("/person"):
      return joinPkgPath("xl/workbook.xml", e.target)
  if f.hasPart("xl/persons/person.xml"):
    return "xl/persons/person.xml"
  ""

proc getPersons*(f: XlsxFile): seq[XlsxPerson] =
  ## Threaded-comment identities from the persons part, in file order.
  let path = personsPartPath(f)
  if path == "": return @[]
  let root = readXmlPart(f, path)
  if root == nil: return @[]
  for p in childElemsL(root, "person"):
    result.add XlsxPerson(id: optAttr(p, "id"),
      displayName: optAttr(p, "displayName"),
      userId: optAttr(p, "userId"))

proc getThreadedComments*(f: XlsxFile,
    sheet: string): seq[XlsxThreadedComment] =
  ## Threaded comments for a sheet via its `/threadedComment` rel,
  ## authors resolved through the persons part. Empty when absent.
  let s = getSheet(f, sheet)
  var target = ""
  for e in f.rels.getOrDefault(s.part):
    if e.relType.endsWith("/threadedComment"):
      target = joinPkgPath(s.part, e.target)
      break
  if target == "": return @[]
  let root = readXmlPart(f, target)
  if root == nil: return @[]
  var byId = initTable[string, string]()
  for p in f.getPersons():
    byId[p.id] = p.displayName
  for cn in childElemsL(root, "threadedComment"):
    let pid = optAttr(cn, "personId")
    result.add XlsxThreadedComment(`ref`: optAttr(cn, "ref"),
      id: optAttr(cn, "id"), personId: pid,
      author: byId.getOrDefault(pid),
      text: deepText(firstChildL(cn, "text")),
      done: boolAttr(cn, "done"))

proc getSparklines*(f: XlsxFile, sheet: string): seq[XlsxSparklineGroup] =
  ## Sparkline groups parsed from the sheet `extLst` (x14), in file order.
  getSheet(f, sheet).sparklines

proc getComments*(f: XlsxFile, sheet: string): seq[XlsxCommentInfo] =
  ## Legacy comments for a sheet via its `/comments` relationship.
  ## Empty when the sheet carries no comments part. Threaded comments
  ## (`xl/threadedComments`) are not read by this getter.
  let s = getSheet(f, sheet)
  let relsNode = readXmlPart(f, sheetRelsPath(s.part))
  if relsNode == nil: return
  var target = ""
  for r in readRels(relsNode):
    if r.relType.endsWith("/comments"):
      target = joinPkgPath(s.part, r.target)
      break
  if target == "": return
  let root = readXmlPart(f, target)
  if root == nil: return
  var authors: seq[string] = @[]
  let authorsNode = firstChildL(root, "authors")
  if authorsNode != nil:
    for a in childElemsL(authorsNode, "author"):
      authors.add childText(a)
  let listNode = firstChildL(root, "commentList")
  if listNode == nil: return
  for cn in childElemsL(listNode, "comment"):
    let aid = intAttr(cn, "authorId", -1)
    var info = XlsxCommentInfo(`ref`: optAttr(cn, "ref"), authorId: aid,
      text: deepText(firstChildL(cn, "text")))
    if aid >= 0 and aid < authors.len:
      info.author = authors[aid]
    result.add info

proc resolveRaw*(f: XlsxFile, c: Cell): string =
  ## Phase A value resolution (excelize `getValueFrom`, raw branch):
  ## shared strings via the SST, inline strings verbatim, everything
  ## else (`b/d/e/n/str`, unset) as the stored `v`. Style formatting
  ## (Phase B) does not apply here.
  case c.cellType
  of ctySharedString:
    if c.raw == "": return ""
    let idx =
      try: parseInt(c.raw)
      except ValueError:
        raise newException(XlsxError,
          "bad shared string index: " & c.raw)
    sharedString(f, idx)
  of ctyInlineString: c.inlineText
  else: c.raw

proc cellDisplayValue*(f: XlsxFile, c: Cell): string =
  ## Formatted cell text (excelize `getValueFrom` + `formattedValue`).
  ## Raw mode (`rawCellValue` opt) or unstyled cells return `resolveRaw`
  ## verbatim; otherwise bools render TRUE/FALSE, ISO dates become
  ## serials, and numbers/dates render under the cell's builtin format
  ## (custom codes fall back to raw until Phase C).
  if f.opts.rawCellValue or c.styleIdx <= 0:
    return resolveRaw(f, c)
  case c.cellType
  of ctySharedString, ctyInlineString:
    resolveRaw(f, c) # text never formats under builtin ids
  of ctyBool:
    if c.raw == "1": "TRUE"
    elif c.raw == "0": "FALSE"
    else: formattedCellValue(f, c.raw, ctyBool, c.styleIdx)
  of ctyDate:
    let (ok, serial) = isoToSerial(c.raw)
    if ok: formattedCellValue(f, serial, ctyDate, c.styleIdx)
    else: c.raw
  of ctyError, ctyFormula:
    c.raw # error text and formula strings pass through unformatted
  of ctyUnset, ctyNumber:
    formattedCellValue(f, generalTrim(c.raw), ctyNumber, c.styleIdx)

proc placeRow(f: XlsxFile, row: XlsxRow): seq[string] =
  ## Row values indexed by column (0-based). Interior gaps pad with "";
  ## trailing blanks never materialize; empty non-formula cells occupy
  ## no slot (excelize `rowXMLHandler` parity, formatted values).
  for c in row.cells:
    let idx = c.col - 1
    let v = cellDisplayValue(f, c)
    if v == "" and not c.hasFormula: continue
    while result.len < idx: result.add ""
    if result.len == idx: result.add v
    else: result[idx] = v # overlapping refs: last wins (malformed input)

proc getRows*(f: XlsxFile, sheet: string): seq[seq[string]] =
  ## All rows as string grids. Row-number gaps surface as empty rows;
  ## rows past the last non-empty row are dropped (excelize parity).
  let s = getSheet(f, sheet)
  var cur = 0
  var maxSet = 0
  for r in s.rows:
    cur = r.r
    let placed = placeRow(f, r)
    if placed.len > 0:
      for _ in maxSet + 1 ..< cur: result.add @[]
      result.add placed
      maxSet = cur

proc getCols*(f: XlsxFile, sheet: string): seq[seq[string]] =
  ## Column-major transpose of `getRows`, trailing blanks trimmed.
  let rows = getRows(f, sheet)
  var width = 0
  for r in rows: width = max(width, r.len)
  result = newSeq[seq[string]](width)
  for r in rows:
    for j in 0 ..< width:
      result[j].add if j < r.len: r[j] else: ""
  for j in 0 ..< result.len:
    while result[j].len > 0 and result[j][^1] == "":
      discard result[j].pop()

proc getMergeCells*(f: XlsxFile, sheet: string): seq[XlsxMerge] =
  ## Merged ranges in file order. `value` is resolved from the anchor cell
  ## when a stored anchor exists. `getRows` intentionally stays
  ## storage-shaped and does not duplicate these values.
  let s = getSheet(f, sheet)
  for m in s.merges:
    var item = m
    if m.anchorCol > 0 and m.anchorRow > 0:
      let (hasAnchor, anchor) = findCell(s, m.anchorCol, m.anchorRow)
      if hasAnchor:
        item.value = cellDisplayValue(f, anchor)
    result.add item

proc isMerged*(f: XlsxFile, sheet, cellRef: string): bool =
  ## Whether a cell lies inside any declared merged range.
  let (col, row) = splitCellRef(cellRef)
  let (found, _) = mergeAt(getSheet(f, sheet), col, row)
  found

proc getCellValue*(f: XlsxFile, sheet, cellRef: string): string =
  ## Cell value with number formatting applied ("", when the cell is
  ## absent). Shared strings are resolved; `rawCellValue` opt returns
  ## stored values verbatim. Merge-covered cells return their anchor value.
  let (col, row) = splitCellRef(cellRef)
  let s = getSheet(f, sheet)
  let (covered, anchor) = mergedCell(s, col, row)
  if covered: return cellDisplayValue(f, anchor)
  let (found, c) = findCell(s, col, row)
  if not found: return ""
  cellDisplayValue(f, c)

proc getCellType*(f: XlsxFile, sheet, cellRef: string): CellType =
  ## Cell data type; `ctyUnset` when the cell is absent or untyped.
  ## Merge-covered cells return their anchor type.
  let (col, row) = splitCellRef(cellRef)
  let s = getSheet(f, sheet)
  let (covered, anchor) = mergedCell(s, col, row)
  if covered: return anchor.cellType
  let (found, c) = findCell(s, col, row)
  if not found: ctyUnset else: c.cellType

proc formatApplied*(f: XlsxFile, sheet, cellRef: string): bool =
  ## Whether the cell's value went through a number format (builtin or
  ## custom). Raw mode and unstyled cells report false.
  if f.opts.rawCellValue: return false
  let (col, row) = splitCellRef(cellRef)
  let s = getSheet(f, sheet)
  let (covered, anchor) = mergedCell(s, col, row)
  var c: Cell
  var found = false
  if covered:
    c = anchor
    found = true
  else:
    (found, c) = findCell(s, col, row)
  if not found or c.styleIdx <= 0: return false
  # Same dispatch as `cellDisplayValue`: text and error cells never
  # format; unset cells resolve as numbers.
  case c.cellType
  of ctySharedString, ctyInlineString, ctyError, ctyFormula: return false
  of ctyUnset:
    return formatInfo(f, generalTrim(c.raw), ctyNumber,
      c.styleIdx).applied
  else:
    return formatInfo(f, c.raw, c.cellType, c.styleIdx).applied

proc getCellStyleIdx*(f: XlsxFile, sheet, cellRef: string): int =
  ## `cellXfs` index of a cell (0 when unstyled or absent). Merge-covered
  ## cells report their anchor's index, like the value getters.
  let (col, row) = splitCellRef(cellRef)
  let s = getSheet(f, sheet)
  let (covered, anchor) = mergedCell(s, col, row)
  if covered: return anchor.styleIdx
  let (found, c) = findCell(s, col, row)
  if not found: 0 else: c.styleIdx

proc getCellStyle*(f: XlsxFile, sheet, cellRef: string): XlsxStyle =
  ## Resolved style of a cell. Unstyled, absent, and out-of-range `s`
  ## cells report the default style (no parts), which is current
  ## formatting behaviour; only bad references and missing sheets raise.
  let idx = getCellStyleIdx(f, sheet, cellRef)
  if idx < 0 or idx >= f.styles.cellXfs.len:
    return XlsxStyle()
  getStyle(f, idx)

proc sharedAnchor(s: XlsxSheet, si: int): tuple[found: bool, cell: Cell] =
  ## Anchor cell of a shared-formula group: the `t="shared"` cell with
  ## matching `si` and a non-empty `ref` (excelize `getSharedFormula`
  ## scan order: row-major, first match wins).
  for r in s.rows:
    for c in r.cells:
      if c.hasFormula and c.formula.ftype == "shared" and
          c.formula.si == si and c.formula.`ref` != "":
        return (true, c)
  (false, Cell())

proc getCellFormula*(f: XlsxFile, sheet, cellRef: string): string =
  ## Formula text ("", when the cell has none). Merge-covered cells return
  ## their anchor formula. Shared-formula cells (`t="shared"`) return the
  ## anchor formula translated by the anchor-to-cell delta — including
  ## the anchor itself, which re-renders through the tokenizer (so
  ## quote-dropping and other tokenizer quirks apply there too, matching
  ## excelize). Dangling `si` values without an anchor read "".
  let (col, row) = splitCellRef(cellRef)
  let s = getSheet(f, sheet)
  let (covered, anchor) = mergedCell(s, col, row)
  var c: Cell
  var found = false
  if covered:
    c = anchor
    found = true
  else:
    (found, c) = findCell(s, col, row)
  if not found or not c.hasFormula: return ""
  if c.formula.ftype == "shared":
    let (hasAnchor, a) = sharedAnchor(s, c.formula.si)
    if not hasAnchor: return ""
    return expandSharedFormula(a.formula.content, a.col, a.row, c.col,
      c.row)
  c.formula.content

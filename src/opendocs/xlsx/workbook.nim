## Copyright (c) 2026 nimbase (MIT, see LICENSE at repo root).
## Portions derived from excelize (https://github.com/qax-os/excelize,
## commit 0434413, 2026-09-18): Copyright (c) 2016-2026 The excelize
## Authors, Copyright (c) 2011-2017 Geoffrey J. Teale, BSD-3-Clause.
## SPDX-License-Identifier: MIT AND BSD-3-Clause
##
## Workbook part: package rels -> workbook path -> sheets, date system.
## Ports of excelize `getWorkbookPath`, `getWorkbookRelsPath`,
## `getWorksheetPath`, `workbookReader`, `getSheetMap`.

type
  XlsxRel = tuple[id, target, relType, mode: string]

proc readRels(node: XmlNode): seq[XlsxRel] =
  for r in childElemsL(node, "Relationship"):
    result.add (optAttr(r, "Id"), optAttr(r, "Target"), optAttr(r, "Type"),
      optAttr(r, "TargetMode"))

proc normPkgPath(t: string): string =
  ## zip-name normalization: backslashes to slashes, leading `/` off.
  result = t.replace("\\", "/")
  if result.startsWith("/"): result = result[1 .. ^1]

proc joinPkgPath(base, target: string): string =
  ## Resolve a rel target against its source part path (handles absolute
  ## `/xl/...` targets and `..` segments; ports `getWorksheetPath`).
  if target.startsWith("/"): return normPkgPath(target)
  let t = normPkgPath(target)
  let dirEnd = base.rfind('/')
  var segs: seq[string]
  if dirEnd >= 0:
    for s in base[0 ..< dirEnd].split('/'): segs.add s
  for s in t.split('/'):
    if s == "" or s == ".": continue
    elif s == "..":
      if segs.len > 0: discard segs.pop()
    else: segs.add s
  segs.join("/")

proc workbookPath(f: XlsxFile): string =
  ## Workbook part via `_rels/.rels` (`officeDocument`), else the
  ## conventional `xl/workbook.xml` fallback.
  let rels = readXmlPart(f, "_rels/.rels")
  if rels != nil:
    for r in readRels(rels):
      if r.relType.endsWith("/officeDocument"):
        return normPkgPath(r.target)
  "xl/workbook.xml"

proc wbInt(n: XmlNode, name: string): tuple[has: bool, val: int] =
  ## Optional-integer workbook attribute: presence flag plus value;
  ## malformed values raise loudly.
  let raw = optAttr(n, name)
  if raw == "": return (false, 0)
  try: (true, parseInt(raw))
  except ValueError:
    raise newException(XlsxError, "bad " & name & " in workbook: " & raw)

proc wbFloat(n: XmlNode, name: string): tuple[has: bool, val: float] =
  ## Optional-float workbook attribute (see `wbInt`).
  let raw = optAttr(n, name)
  if raw == "": return (false, 0.0)
  try: (true, parseFloat(raw))
  except ValueError:
    raise newException(XlsxError, "bad " & name & " in workbook: " & raw)

proc loadWorkbook(f: XlsxFile) =
  ## Eager workbook parse: sheet order/ids/parts + date system.
  let wbPath = workbookPath(f)
  let root = readXmlPart(f, wbPath)
  if root == nil:
    raise newException(XlsxError, "missing required part: " & wbPath)
  if localName(root.tag) != "workbook":
    raise newException(XlsxError,
      wbPath & " root is <" & root.tag & ">, want <workbook>")
  let pr = firstChildL(root, "workbookPr")
  f.date1904 = boolAttr(pr, "date1904")
  f.hasWorkbookPr = pr != nil
  if pr != nil:
    f.workbookPr.showObjects = optAttr(pr, "showObjects")
    let (hSbot, vSbot) = optApply(pr, "showBorderUnselectedTables")
    f.workbookPr.hasShowBorderUnselectedTables = hSbot
    f.workbookPr.showBorderUnselectedTables = vSbot
    f.workbookPr.filterPrivacy = boolAttr(pr, "filterPrivacy")
    f.workbookPr.promptedSolutions = boolAttr(pr, "promptedSolutions")
    let (hSia, vSia) = optApply(pr, "showInkAnnotation")
    f.workbookPr.hasShowInkAnnotation = hSia
    f.workbookPr.showInkAnnotation = vSia
    f.workbookPr.backupFile = boolAttr(pr, "backupFile")
    let (hSel, vSel) = optApply(pr, "saveExternalLinkValues")
    f.workbookPr.hasSaveExternalLinkValues = hSel
    f.workbookPr.saveExternalLinkValues = vSel
    f.workbookPr.updateLinks = optAttr(pr, "updateLinks")
    f.workbookPr.codeName = optAttr(pr, "codeName")
    f.workbookPr.hidePivotFieldList = boolAttr(pr, "hidePivotFieldList")
    f.workbookPr.showPivotChartFilter = boolAttr(pr, "showPivotChartFilter")
    f.workbookPr.allowRefreshQuery = boolAttr(pr, "allowRefreshQuery")
    f.workbookPr.publishItems = boolAttr(pr, "publishItems")
    f.workbookPr.checkCompatibility = boolAttr(pr, "checkCompatibility")
    let (hAc, vAc) = optApply(pr, "autoCompressPictures")
    f.workbookPr.hasAutoCompressPictures = hAc
    f.workbookPr.autoCompressPictures = vAc
    f.workbookPr.refreshAllConnections = boolAttr(pr,
      "refreshAllConnections")
    f.workbookPr.defaultThemeVersion = optAttr(pr, "defaultThemeVersion")
  let fv = firstChildL(root, "fileVersion")
  f.hasFileVersion = fv != nil
  if fv != nil:
    f.fileVersion.appName = optAttr(fv, "appName")
    f.fileVersion.codeName = optAttr(fv, "codeName")
    f.fileVersion.lastEdited = optAttr(fv, "lastEdited")
    f.fileVersion.lowestEdited = optAttr(fv, "lowestEdited")
    f.fileVersion.rupBuild = optAttr(fv, "rupBuild")
  let wp = firstChildL(root, "workbookProtection")
  f.hasWorkbookProtection = wp != nil
  if wp != nil:
    f.workbookProtection.lockRevision = boolAttr(wp, "lockRevision")
    f.workbookProtection.lockStructure = boolAttr(wp, "lockStructure")
    f.workbookProtection.lockWindows = boolAttr(wp, "lockWindows")
    f.workbookProtection.revisionsAlgorithmName = optAttr(wp,
      "revisionsAlgorithmName")
    f.workbookProtection.revisionsHashValue = optAttr(wp,
      "revisionsHashValue")
    f.workbookProtection.revisionsSaltValue = optAttr(wp,
      "revisionsSaltValue")
    f.workbookProtection.revisionsSpinCount =
      wbInt(wp, "revisionsSpinCount").val
    f.workbookProtection.workbookAlgorithmName = optAttr(wp,
      "workbookAlgorithmName")
    f.workbookProtection.workbookHashValue = optAttr(wp, "workbookHashValue")
    f.workbookProtection.workbookSaltValue = optAttr(wp, "workbookSaltValue")
    f.workbookProtection.workbookSpinCount =
      wbInt(wp, "workbookSpinCount").val
  let bvs = firstChildL(root, "bookViews")
  if bvs != nil:
    for vn in childElemsL(bvs, "workbookView"):
      var view = XlsxBookView(visibility: optAttr(vn, "visibility"),
        minimized: boolAttr(vn, "minimized"),
        xWindow: optAttr(vn, "xWindow"), yWindow: optAttr(vn, "yWindow"))
      let (h1, v1) = optApply(vn, "showHorizontalScroll")
      view.hasShowHorizontalScroll = h1
      view.showHorizontalScroll = v1
      let (h2, v2) = optApply(vn, "showVerticalScroll")
      view.hasShowVerticalScroll = h2
      view.showVerticalScroll = v2
      let (h3, v3) = optApply(vn, "showSheetTabs")
      view.hasShowSheetTabs = h3
      view.showSheetTabs = v3
      let (h4, v4) = wbInt(vn, "windowWidth")
      view.hasWindowWidth = h4
      view.windowWidth = v4
      let (h5, v5) = wbInt(vn, "windowHeight")
      view.hasWindowHeight = h5
      view.windowHeight = v5
      let (h6, v6) = wbFloat(vn, "tabRatio")
      view.hasTabRatio = h6
      view.tabRatio = v6
      let (h7, v7) = wbInt(vn, "firstSheet")
      view.hasFirstSheet = h7
      view.firstSheet = v7
      let (h8, v8) = wbInt(vn, "activeTab")
      view.hasActiveTab = h8
      view.activeTab = v8
      let (h9, v9) = optApply(vn, "autoFilterDateGrouping")
      view.hasAutoFilterDateGrouping = h9
      view.autoFilterDateGrouping = v9
      f.bookViews.add view
  let cp = firstChildL(root, "calcPr")
  f.hasCalcPr = cp != nil
  if cp != nil:
    f.calcPr.calcId = wbInt(cp, "calcId").val
    f.calcPr.calcMode = optAttr(cp, "calcMode")
    f.calcPr.fullCalcOnLoad = boolAttr(cp, "fullCalcOnLoad")
    f.calcPr.refMode = optAttr(cp, "refMode")
    f.calcPr.iterate = boolAttr(cp, "iterate")
    f.calcPr.iterateCount = wbInt(cp, "iterateCount").val
    f.calcPr.iterateDelta = wbFloat(cp, "iterateDelta").val
    let (hCc, vCc) = optApply(cp, "concurrentCalc")
    f.calcPr.hasConcurrentCalc = hCc
    f.calcPr.concurrentCalc = vCc
    f.calcPr.concurrentManualCount = wbInt(cp, "concurrentManualCount").val
    f.calcPr.forceFullCalc = boolAttr(cp, "forceFullCalc")
    f.calcPr.calcCompleted = boolAttr(cp, "calcCompleted")
    f.calcPr.calcOnSave = boolAttr(cp, "calcOnSave")
    f.calcPr.fullPrecision = boolAttr(cp, "fullPrecision")
  let sheets = firstChildL(root, "sheets")
  if sheets == nil:
    raise newException(XlsxError, wbPath & " has no sheets")
  # Workbook rels map rId -> sheet part.
  let wbDirEnd = wbPath.rfind('/')
  let relsPath =
    if wbDirEnd < 0: "_rels/" & wbPath & ".rels"
    else: wbPath[0 .. wbDirEnd] & "_rels/" & wbPath[wbDirEnd + 1 .. ^1] &
      ".rels"
  var relTargets = initTable[string, string]()
  var relTypes = initTable[string, string]()
  let relsNode = readXmlPart(f, relsPath)
  if relsNode != nil:
    for r in readRels(relsNode):
      relTargets[r.id] = joinPkgPath(wbPath, r.target)
      relTypes[r.id] = r.relType
  for s in childElemsL(sheets, "sheet"):
    let name = optAttr(s, "name")
    if name == "": continue # unnamed sheet entries carry no data
    let rid = optAttr(s, "r:id")
    f.sheetOrder.add name
    f.sheetIds[name] = intAttr(s, "sheetId", 0)
    let state = optAttr(s, "state")
    if state != "": f.sheetStates[name] = state
    if rid != "" and relTargets.hasKey(rid):
      f.sheetParts[name] = relTargets[rid]
    let rtype = if rid != "": relTypes.getOrDefault(rid) else: ""
    f.sheetKinds[name] = if rtype.endsWith("/chartsheet"): "chartsheet"
      elif rtype.endsWith("/worksheet") or rtype == "": "worksheet"
      else: "other"
    # else: dialogsheet/macrosheet or dangling ref; getters report it.
  f.conformance = optAttr(root, "conformance")
  let fgNode = firstChildL(root, "functionGroups")
  f.hasFunctionGroups = fgNode != nil
  if fgNode != nil:
    f.functionGroupsCount = wbInt(fgNode, "builtInGroupCount").val
    for gn in childElemsL(fgNode, "functionGroup"):
      f.functionGroups.add XlsxFunctionGroup(name: optAttr(gn, "name"))
  let erNode = firstChildL(root, "externalReferences")
  f.hasExternalReferences = erNode != nil
  if erNode != nil:
    for en in childElemsL(erNode, "externalReference"):
      f.externalReferences.add optAttr(en, "r:id")
  let pcNode = firstChildL(root, "pivotCaches")
  f.hasPivotCaches = pcNode != nil
  if pcNode != nil:
    for pn in childElemsL(pcNode, "pivotCache"):
      f.pivotCaches.add XlsxPivotCache(
        cacheId: wbInt(pn, "cacheId").val, rid: optAttr(pn, "r:id"))
  let frNode = firstChildL(root, "fileRecoveryPr")
  f.hasFileRecoveryPr = frNode != nil
  if frNode != nil:
    f.fileRecoveryPr.autoRecover = boolAttr(frNode, "autoRecover")
    f.fileRecoveryPr.crashSave = boolAttr(frNode, "crashSave")
    f.fileRecoveryPr.dataExtractLoad = boolAttr(frNode, "dataExtractLoad")
    f.fileRecoveryPr.repairLoad = boolAttr(frNode, "repairLoad")
  for slot in ["fileSharing", "AlternateContent", "oleSize",
      "customWorkbookViews", "smartTagPr", "smartTagTypes",
      "webPublishing", "webPublishObjects", "extLst"]:
    let slotNode = firstChildL(root, slot)
    if slotNode != nil:
      f.preservedWorkbook.add XlsxPreservedElement(tag: slot,
        xml: toXml(slotNode))
  let names = firstChildL(root, "definedNames")
  if names != nil:
    for dn in childElemsL(names, "definedName"):
      let name = optAttr(dn, "name")
      if name == "":
        raise newException(XlsxError,
          wbPath & " has a defined name without a name")
      var refersTo = childText(dn)
      if refersTo.startsWith("="): refersTo = refersTo[1 .. ^1]
      let local = optAttr(dn, "localSheetId")
      var scope = "Workbook"
      if local != "":
        let idx =
          try: parseInt(local)
          except ValueError:
            raise newException(XlsxError,
              wbPath & " has a bad localSheetId: " & local)
        if idx < 0 or idx >= f.sheetOrder.len:
          raise newException(XlsxError,
            wbPath & " has a localSheetId outside workbook order: " & local)
        scope = f.sheetOrder[idx]
      f.definedNames.add XlsxDefinedName(name: name, refersTo: refersTo,
        scope: scope, hidden: boolAttr(dn, "hidden"),
        comment: optAttr(dn, "comment"))

proc relOwnerPart(name: string): tuple[ok: bool, owner: string] =
  ## `_rels/.rels` -> root owner ""; `a/_rels/b.xml.rels` -> `a/b.xml`.
  if name == "_rels/.rels": return (true, "")
  let slash = name.rfind("/_rels/")
  if slash < 0: return (false, "")
  let dir = name[0 ..< slash]
  let file = name[slash + 7 ..< name.len - 5]
  (true, dir & "/" & file)

proc loadPackageGraph(f: XlsxFile) =
  ## Eager package-graph parse for open-edit preservation: every
  ## `.rels` part keyed by owner part, content-type Defaults and
  ## Overrides in file order, plus scalar app props and the typed
  ## custom-property list. Absent parts stay empty (never errors);
  ## malformed XML raises via `readXmlPart` like other parts.
  for e in f.archive.entries:
    if not e.name.endsWith(".rels"): continue
    let (ok, owner) = relOwnerPart(e.name)
    if not ok: continue
    let root = readXmlPart(f, e.name)
    if root == nil: continue
    if not f.rels.hasKey(owner): f.rels[owner] = @[]
    for r in readRels(root):
      f.rels[owner].add XlsxRelEntry(id: r.id, target: r.target,
        relType: r.relType, targetMode: r.mode)
  let ctRoot = readXmlPart(f, "[Content_Types].xml")
  if ctRoot != nil:
    f.hasContentTypes = true
    for d in childElemsL(ctRoot, "Default"):
      f.contentDefaults.add XlsxContentDefault(
        extension: optAttr(d, "Extension"),
        contentType: optAttr(d, "ContentType"))
    for o in childElemsL(ctRoot, "Override"):
      f.contentOverrides.add XlsxContentOverride(
        partName: optAttr(o, "PartName"),
        contentType: optAttr(o, "ContentType"))
  let appRoot = readXmlPart(f, "docProps/app.xml")
  if appRoot != nil and localName(appRoot.tag) == "Properties":
    f.hasAppProps = true
    f.appProps.`template` = childText(firstChildL(appRoot, "Template"))
    f.appProps.manager = childText(firstChildL(appRoot, "Manager"))
    f.appProps.company = childText(firstChildL(appRoot, "Company"))
    f.appProps.application = childText(firstChildL(appRoot, "Application"))
    f.appProps.appVersion = childText(firstChildL(appRoot, "AppVersion"))
    let lud = firstChildL(appRoot, "LinksUpToDate")
    if lud != nil:
      f.appProps.hasLinksUpToDate = true
      f.appProps.linksUpToDate = childText(lud).strip().toLowerAscii() in
        ["1", "true", "on", "yes"]
    let ds = firstChildL(appRoot, "DocSecurity")
    if ds != nil:
      let raw = childText(ds).strip()
      if raw != "":
        f.appProps.hasDocSecurity = true
        try: f.appProps.docSecurity = parseInt(raw)
        except ValueError:
          raise newException(XlsxError, "bad DocSecurity in app.xml: " & raw)
    let sc = firstChildL(appRoot, "ScaleCrop")
    if sc != nil:
      f.appProps.hasScaleCrop = true
      f.appProps.scaleCrop = childText(sc).strip().toLowerAscii() in
        ["1", "true", "on", "yes"]
  let custRoot = readXmlPart(f, "docProps/custom.xml")
  if custRoot != nil and localName(custRoot.tag) == "Properties":
    for p in childElemsL(custRoot, "property"):
      let pname = optAttr(p, "name")
      if pname == "": continue
      var entry = XlsxCustomProp(name: pname)
      let (hasPid, pid) = wbInt(p, "pid")
      entry.hasPid = hasPid
      entry.pid = pid
      for c in p.children:
        if c.kind != xnElement: continue
        entry.vtType = localName(c.tag)
        entry.text = childText(c)
        break
      f.customPropsList.add entry

proc loadCalcChain(f: XlsxFile) =
  ## Parse `xl/calcChain.xml` tolerantly: malformed/absent chains
  ## simply report absent (open-edit then drops + forces recalc).
  var root: XmlNode = nil
  try:
    root = readXmlPart(f, "xl/calcChain.xml")
  except XlsxError:
    root = nil
  if root == nil or localName(root.tag) != "calcChain":
    return
  f.hasCalcChain = true
  for cn in childElemsL(root, "c"):
    f.calcChain.add XlsxCalcChainEntry(
      sheetId: intAttr(cn, "i", 0), `ref`: optAttr(cn, "r"),
      l: boolAttr(cn, "l"), s: boolAttr(cn, "s"),
      t: boolAttr(cn, "t"), a: boolAttr(cn, "a"))

proc getDefinedNames*(f: XlsxFile): seq[XlsxDefinedName] =
  ## Defined names in workbook order. Worksheet scope wins over workbook
  ## scope when callers resolve collisions; that precedence is left to the
  ## caller so writers can see the raw list.
  f.definedNames

proc resolveSheetName*(f: XlsxFile, name: string): string =
  ## Canonical sheet name (case-insensitive, excelize parity).
  ## Raises XlsxError for unknown sheets.
  for n in f.sheetOrder:
    if n.cmpIgnoreCase(name) == 0: return n
  raise newException(XlsxError, "unknown sheet: " & name)

proc sheetPart*(f: XlsxFile, name: string): string =
  ## Sheet part path for a (possibly any-case) sheet name.
  let real = resolveSheetName(f, name)
  if not f.sheetParts.hasKey(real):
    raise newException(XlsxError,
      "sheet has no worksheet part: " & real)
  f.sheetParts[real]

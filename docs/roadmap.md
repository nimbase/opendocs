# Roadmap and Limits

From `README.md:309-327`:

Done:

- ZIP package layer (stored/deflated, writer, spill-to-disk)
- DOCX reader (runs, tables, numbering, styles, images, headers/footers, notes, comments, textboxes, SDT)
- DOCX writer (full package assembly, model-identical round-trips, LibreOffice PDF acceptance)
- DOCX typed fields (complex + simple, all instruction kinds)
- DOCX tracked changes (run/body wrappers, marks, changes, ranges, rsids, accept-view text)
- PDF read/write (parse, build, rewrite, incremental update)
- Encryption RC4, AES-128, AES-256 (R2-R6)
- Signatures: placeholders, detached PKCS#7/CAdES-BES signing, full
  verification (digest, crypto, chain to trust), RFC 3161 timestamps,
  certificates-only DSS (transport, not LTV), page previews via poppler
- Form filling/flattening, XFDF export/import, merge/split, attachments,
  text extraction with position, font embedding with subsetting, images,
  page organize (rotate/boxes/delete/append), outline/label/annot drafts,
  redact mark/apply/verify, image optimize with space audit,
  incremental saves
- XLSX Phase A (lazy sheets, shared strings, raw values, A1 utils; xlsx/xlsm/xltx/xltm/xlam open flow)
- XLSX Phase B (eager styles, builtin formats, dates, 576-cell excelize oracle parity)
- DOCX high-level builder, accept/reject revisions API

Todo:

- Legacy DOC read + write (binary Word format)
- ODT read + write
- RTF read + write
- TXT read + write done (encoding detect, BOM, line endings, mmap, utilities)
- XLSX Phase C done (rich text, hyperlinks, merges, dimensions, formulas, docProps)
- XLSX writer W1 done (fresh build, all five cell types, SST dedupe, spill-to-disk, carry-through)
- XLSX writer W2 done (merges, column/row geometry, hyperlinks + sheet rels, defined names)
- XLSX writer W3 done (cell styles, builtin + custom number formats, theme part)
- XLSX writer W4 done (open-edit with carry-through minus calc chain)
- XLSX writer W3+ P0 done (gradient fills, named styles, emit fidelity fixes)
- XLSX writer W3+ P1 done (color specs, gradient authoring, dxfs/CF/DV, row/col styles)
- XLSX writer W3+ P2a done (sheetPr/sheetViews/sheetFormatPr, workbook structs, sheet state, calcPr)
- XLSX writer W3+ P2b done (printOptions, pageSetup/margins, headerFooter, breaks)
- XLSX writer W3+ P2c done (sheetProtection, autoFilter/sortState, drawing/table refs, preserved inner XML)
- XLSX writer W3+ P2d done (workbook structs, package rels/content-types preservation, app/custom props)
- XLSX writer W3+ P3 done (edit ops: clear/remove/rename/reorder)
- XLSX writer W4a done (chartsheet carry-through on open-edit)
- XLSX writer W4b done (array/dataTable formula preservation and authoring)
- XLSX writer W4c done (table/ListObject authoring)
- XLSX writer W4d done (picture authoring with carried-drawing merge)
- XLSX writer W4e done (legacy comment authoring with carried merge, getComments reader)
- XLSX writer W4f done (rich-text run preservation and setCellRichText authoring)
- XLSX writer W4g done (row/column insert/delete with reference rewriting)
- XLSX writer W4h done (threaded comments read/author with persons merge)
- XLSX writer W4i done (sparkline groups read/author with extLst merge)
- XLSX writer W4j done (minimal pivot table authoring)
- XLSX writer W4k done (modeled calcChain with dirty-cell filtering)
- XLSX writer W4l done (minimal line/bar/col/area chart authoring)
- [x] XLSX Phase D (read-only OLE for `vbaProject.bin`: ole2 reader, VBA listing, extension consistency)
- [ ] OLE decryption (password-protected workbooks raise a distinct error; ECMA-376 decrypt deferred)
- PPTX read + write

## Limits and errors

- `PdfLimits(maxPages, maxScanBytes, maxObjects, maxWalkDepth, maxContentOps, maxImagePixels, maxNestedXObject)` — `defaultPdfLimits()`, `checkCount()`. Violations raise `PdfError`.
- ZIP `DefaultMaxEntryBytes = 64MB` caps inflation per entry. DOCX `DefaultSpillThresholdBytes = 64 MiB`, `DefaultSpillCapBytes = 512 MiB`. XLSX `DefaultXlsxSpillThresholdBytes = 64MB`, `DefaultXlsxSpillCapBytes = 512MB`.
- `XlsxMaxRows = 1048576`, `XlsxMaxCols = 16384`.
- Strict XML: mismatched tags -> `DocxError`/`XlsxError`. Corrupt packages name the offending part.
- Encrypted PDFs need password; merge/write/forms/attach/sign reject encrypted inputs. Encrypted XLSX OLE rejected safely.
- JPX and CCITT G3-1D/G4 images decode (pure Nim); JBIG2 passes through, CCITT K>0 fails. Lab/Pattern color spaces fail. `R5` encryption and non-`Standard` filters rejected.
- Unmapped CJK codes stay U+FFFD, never guessed.

defmodule Rail.Triage.Utils.ReadXlsxSheetsTest do
  use Rail.DataCase, async: true

  import Rail.Triage.Utils.ReadXlsxSheets

  @main ~s(xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main")

  test "every sheet reads in the workbook's order as CSV, with its shared strings and its numbers as stored" do
    shared =
      ~s(<sst #{@main}><si><t>Item</t></si><si><t>Cost</t></si><si><r><t>Chicken </t></r><r><rPr><b/></rPr><t>Breast</t></r><rPh><t>ignored</t></rPh></si><si><t>Lid, 12" "deli"</t></si></sst>)

    products =
      xlsx_sheet(
        ~s(<row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c></row>) <>
          ~s(<row r="2"><c r="A2" t="s"><v>2</v></c><c r="B2"><v>4.25</v></c></row>) <>
          ~s(<row r="3"><c r="A3" t="s"><v>3</v></c><c r="B3"><v>0.3</v></c></row>)
      )

    notes = xlsx_sheet(~s(<row r="1"><c r="A1" t="inlineStr"><is><t>Check these</t></is></c></row>))
    expected = ~s(Item,Cost\nChicken Breast,4.25\n"Lid, 12"" ""deli""",0.3\n)

    assert {:ok, [{"Products", ^expected}, {"Notes", "Check these\n"}]} =
             read_xlsx_sheets(xlsx_workbook([{"Products", products}, {"Notes", notes}], shared: shared))
  end

  test "a cell keeps its column through gaps, blank rows and cells drop out, and cells without a reference follow on" do
    rows =
      ~s(<row r="1"><c r="C1" t="str"><v>third</v></c></row>) <>
        ~s(<row r="2"><c r="A2" s="0"/><c r="B2"><v></v></c></row>) <>
        ~s(<row r="3"><c t="b"><v>1</v></c><c t="b"><v>0</v></c><c t="e"><v>#N/A</v></c></row>) <>
        ~s(<row r="4"><c r="B4" t="inlineStr"><is><t>Name</t><rPh><t>skipped</t></rPh></is></c></row>) <>
        ~s[<row r="5"><c r="A5" t="s"><v>9</v></c><c r="B5"><f>SUM(1)</f><v>1</v></c><c r="a5"><v>7</v></c></row>]

    assert {:ok, [{"Sheet1", ",,third\nTRUE,FALSE,#N/A\n,Name\n,1,7\n"}]} =
             read_xlsx_sheets(xlsx_workbook([{"Sheet1", xlsx_sheet(rows)}]))
  end

  test "dates and times show as ISO 8601 by their style, in either date system, and other styles stay numbers" do
    styles =
      ~s(<styleSheet #{@main}><numFmts count="5">) <>
        ~s(<numFmt numFmtId="164" formatCode="yyyy\\-mm\\-dd hh:mm"/>) <>
        ~s(<numFmt numFmtId="165" formatCode="[$-409]mmmm"/>) <>
        ~s(<numFmt numFmtId="166" formatCode="[h]:mm"/>) <>
        ~s(<numFmt numFmtId="167" formatCode="&quot;day&quot; #,##0.00;[Red]0"/>) <>
        ~s(<numFmt numFmtId="168" formatCode="d-mmm"/>) <>
        ~s(</numFmts><cellStyleXfs count="1"><xf numFmtId="14"/></cellStyleXfs><cellXfs count="9">) <>
        ~s(<xf numFmtId="0"/><xf numFmtId="14"/><xf numFmtId="20"/><xf numFmtId="22"/><xf numFmtId="164"/>) <>
        ~s(<xf numFmtId="165"/><xf numFmtId="166"/><xf numFmtId="167"/><xf numFmtId="168"/><xf/>) <>
        ~s(</cellXfs></styleSheet>)

    cells =
      [{"0", "46000"}, {"1", "46000"}, {"1", "45"}, {"2", "0.75"}, {"3", "46000.5"}, {"4", "46000.99999999"}] ++
        [{"5", "46000"}, {"6", "0.5"}, {"7", "12"}, {"8", "46000"}, {"9", "3"}, {"1", "-1"}, {"1", "soon"}]

    row = Enum.map_join(cells, fn {style, value} -> ~s(<c s="#{style}"><v>#{value}</v></c>) end)

    expected =
      "46000,2025-12-09,1900-02-14,18:00:00,2025-12-09 12:00:00,2025-12-10 00:00:00," <>
        "2025-12-09,12:00:00,12,2025-12-09,3,-1,soon\n"

    assert {:ok, [{"Dates", ^expected}]} =
             read_xlsx_sheets(xlsx_workbook([{"Dates", xlsx_sheet(~s(<row>#{row}</row>))}], styles: styles))

    assert {:ok, [{"Dates", "2029-12-10\n"}]} =
             read_xlsx_sheets(
               xlsx_workbook([{"Dates", xlsx_sheet(~s(<row><c s="1"><v>46000</v></c></row>))}],
                 styles: styles,
                 workbook_pr: ~s(<workbookPr date1904="1"/>)
               )
             )
  end

  test "a sheet named by an absolute target, or by none, still reads" do
    one = xlsx_sheet(~s(<row><c t="inlineStr"><is><t>one</t></is></c></row>))

    assert {:ok, [{"One", "one\n"}]} = read_xlsx_sheets(xlsx_workbook([{"One", one}], absolute: true))

    body =
      xlsx_zip([
        {"xl/workbook.xml",
         ~s(<workbook #{@main} xmlns:r="r"><sheets><sheet name="Chart" sheetId="1" r:id="rId9"/></sheets></workbook>)},
        {"xl/_rels/workbook.xml.rels", ~s(<Relationships/>)}
      ])

    assert {:ok, [{"Chart", ""}]} = read_xlsx_sheets(body)
  end

  test "anything that is not a readable workbook is unreadable" do
    good = xlsx_sheet("<row/>")

    assert {:error, :unreadable} = read_xlsx_sheets("not a zip")
    assert {:error, :unreadable} = read_xlsx_sheets(xlsx_zip([{"word/document.xml", "<document/>"}]))
    assert {:error, :unreadable} = read_xlsx_sheets(xlsx_workbook([{"Broken", "<worksheet><sheetData><row>"}]))
    assert {:error, :unreadable} = read_xlsx_sheets(xlsx_workbook([{"Fine", good}], shared: "<sst><si>"))
    assert {:error, :unreadable} = read_xlsx_sheets(xlsx_workbook([{"Fine", good}], styles: "<styleSheet>"))

    entity = ~s(<!DOCTYPE lol [<!ENTITY lol "lol">]><worksheet #{@main}><sheetData/></worksheet>)
    assert {:error, :unreadable} = read_xlsx_sheets(xlsx_workbook([{"Entities", entity}]))
  end

  test "a workbook that unzips past the limit is unreadable without being unzipped" do
    huge = :binary.copy("0", 50_000_001)
    assert {:error, :unreadable} = read_xlsx_sheets(xlsx_workbook([{"Huge", huge}]))
  end
end

// Hein Pharmacy daily Excel sync. Deploy only after setting SUPABASE_URL,
// SUPABASE_ANON_KEY, SUPABASE_SERVICE_ROLE_KEY and EXCEL_SYNC_CRON_SECRET.
import { createClient } from "npm:@supabase/supabase-js@2";
import ExcelJS from "npm:exceljs@4.4.0";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const BUCKET = "pharmacy-excel";
const TEMPLATE_NAME = "template/master.xlsx";
const MIME = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet";
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });
const normalize = (v: unknown) => String(v ?? "").trim().toLocaleLowerCase();

async function allRows(client: any, table: string, select: string, pharmacyId: string, extra = "") {
  const rows: any[] = [];
  for (let from = 0; ; from += 1000) {
    let q = client.from(table).select(select).eq("pharmacy_id", pharmacyId).order("id", { ascending: true });
    if (extra) q = q.or(extra);
    const { data, error } = await q.range(from, from + 999);
    if (error) throw new Error(table + ": " + error.message);
    rows.push(...(data ?? []));
    if (!data || data.length < 1000) break;
  }
  return rows;
}
function cloneStyle(source: any, target: any) {
  target.style = structuredClone(source.style ?? {});
  if (source.numFmt) target.numFmt = source.numFmt;
}
function copyRowStyle(ws: any, sourceRow: number, targetRow: number, maxCol: number) {
  const src = ws.getRow(sourceRow), dst = ws.getRow(targetRow);
  dst.height = src.height;
  for (let c = 1; c <= maxCol; c++) cloneStyle(src.getCell(c), dst.getCell(c));
}
function writeFormula(cell: any, formula: string) { cell.value = { formula }; }
function excelDate(dateText: string | null) {
  if (!dateText) return null;
  const [y, m, d] = dateText.split("-").map(Number);
  return new Date(Date.UTC(y, m - 1, d, 12, 0, 0));
}
function expiryStatus(dateText: string | null) {
  if (!dateText) return "";
  const todayMyanmar = new Date(Date.now() + 390 * 60 * 1000);
  const exp = excelDate(dateText)!;
  const days = Math.floor((Date.UTC(exp.getUTCFullYear(), exp.getUTCMonth(), exp.getUTCDate()) -
    Date.UTC(todayMyanmar.getUTCFullYear(), todayMyanmar.getUTCMonth(), todayMyanmar.getUTCDate())) / 86400000);
  return days < 0 ? "❌ EXPIRED" : days <= 90 ? "⚠️ EXPIRING SOON" : "✅ OK";
}
function ensureSheet(wb: any, name: string, headers: string[]) {
  let ws = wb.getWorksheet(name);
  if (!ws) {
    ws = wb.addWorksheet(name);
    ws.addRow(headers);
    ws.getRow(1).font = { bold: true, color: { argb: "FFFFFFFF" } };
    ws.getRow(1).fill = { type: "pattern", pattern: "solid", fgColor: { argb: "FF43A047" } };
    ws.views = [{ state: "frozen", ySplit: 1 }];
    ws.autoFilter = { from: "A1", to: String.fromCharCode(64 + headers.length) + "1" };
  }
  return ws;
}
async function sha256(bytes: Uint8Array) {
  const digest = await crypto.subtle.digest("SHA-256", Uint8Array.from(bytes).buffer);
  return [...new Uint8Array(digest)].map(x => x.toString(16).padStart(2, "0")).join("");
}

Deno.serve(async (req) => {
  let auditRunId: string | null = null;
  let auditAdmin: any = null;
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "POST required" }, 405);
  try {
    const url = Deno.env.get("SUPABASE_URL")!;
    const anon = Deno.env.get("SUPABASE_ANON_KEY")!;
    const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const admin = createClient(url, serviceKey, { auth: { persistSession: false } });
    auditAdmin = admin;
    const authHeader = req.headers.get("Authorization") ?? "";
    const isScheduled = req.headers.get("x-excel-cron-secret") === Deno.env.get("EXCEL_SYNC_CRON_SECRET")
      && !!Deno.env.get("EXCEL_SYNC_CRON_SECRET");
    let userId: string | null = null;
    let pharmacyId: string | null = null;
    let action = "generate";
    let uploadBytes: Uint8Array | null = null;

    if (isScheduled) {
      const body = await req.json().catch(() => ({}));
      action = body.action ?? "generate";
      pharmacyId = body.pharmacy_id ?? null;
    } else {
      if (!authHeader.startsWith("Bearer ")) return json({ error: "Login required" }, 401);
      const client = createClient(url, anon, { global: { headers: { Authorization: authHeader } }, auth: { persistSession: false } });
      const { data: userData, error: authError } = await client.auth.getUser();
      if (authError || !userData.user) return json({ error: "Invalid session" }, 401);
      userId = userData.user.id;
      if (req.headers.get("content-type")?.includes("multipart/form-data")) {
        const form = await req.formData();
        action = String(form.get("action") ?? "upload_template");
        pharmacyId = String(form.get("pharmacy_id") ?? "");
        const file = form.get("file");
        if (file instanceof File) uploadBytes = new Uint8Array(await file.arrayBuffer());
      } else {
        const body = await req.json();
        action = body.action ?? "generate";
        pharmacyId = body.pharmacy_id ?? null;
      }
    }
    if (!pharmacyId) return json({ error: "pharmacy_id required" }, 400);
    const { data: member, error: memberError } = await admin.from("pharmacy_members")
      .select("role,active").eq("pharmacy_id", pharmacyId).eq("user_id", userId ?? "00000000-0000-0000-0000-000000000000")
      .eq("active", true).maybeSingle();
    if (!isScheduled && (memberError || !member)) return json({ error: "Pharmacy access denied" }, 403);
    if (action === "upload_template") {
      if (isScheduled || member?.role !== "owner") return json({ error: "Owner only" }, 403);
      if (!uploadBytes || uploadBytes.length < 100 || uploadBytes.length > 25 * 1024 * 1024) return json({ error: "Valid Excel file under 25 MB required" }, 400);
      if (new TextDecoder().decode(uploadBytes.slice(0, 2)) !== "PK") return json({ error: "File is not an XLSX workbook" }, 400);
      const { error } = await admin.storage.from(BUCKET).upload(pharmacyId + "/" + TEMPLATE_NAME, uploadBytes, { contentType: MIME, upsert: true });
      if (error) throw error;
      return json({ uploaded: true, template: TEMPLATE_NAME });
    }
    if (action !== "generate") return json({ error: "Unknown action" }, 400);
    const { data: template, error: templateError } = await admin.storage.from(BUCKET).download(pharmacyId + "/" + TEMPLATE_NAME);
    if (templateError || !template) return json({ error: "Upload the master Excel template first" }, 409);

    const [products, batches, suppliers, sales, saleItems, purchaseHeaders, purchaseItems] = await Promise.all([
      allRows(admin, "products", "id,name,barcode,min_stock,deleted_at", pharmacyId),
      allRows(admin, "batches", "id,product_id,qty,buying_cost,selling_price,expiry_date,supplier_id,supplier_name_snapshot,updated_at,deleted_at", pharmacyId),
      allRows(admin, "suppliers", "id,name,phone", pharmacyId),
      allRows(admin, "sales", "id,created_at,receipt_number,total,sync_state", pharmacyId),
      allRows(admin, "sale_items", "id,sale_id,product_id,batch_id,qty,unit_price,unit_cost,created_at", pharmacyId),
      allRows(admin, "purchase_headers", "id,created_at,supplier_id,supplier_name_snapshot,total,deleted_at", pharmacyId),
      allRows(admin, "purchase_items", "id,purchase_id,product_id,batch_id,qty,cost,created_at", pharmacyId),
    ]);
    const activeProducts = products.filter((p: any) => !p.deleted_at);
    const activeBatches = batches.filter((b: any) => !b.deleted_at);
    const productById = new Map(activeProducts.map((p: any) => [p.id, p]));
    const supplierById = new Map(suppliers.map((s: any) => [s.id, s]));
    const batchesByProduct = new Map<string, any[]>();
    for (const b of activeBatches) {
      const list = batchesByProduct.get(b.product_id) ?? [];
      list.push(b); batchesByProduct.set(b.product_id, list);
    }
    const salesById = new Map(sales.filter((s: any) => s.sync_state !== "rejected").map((s: any) => [s.id, s]));
    const wb = new ExcelJS.Workbook();
    await wb.xlsx.load(await template.arrayBuffer());
    wb.calcProperties = { fullCalcOnLoad: true };
    const requiredSheets = ["Master_Sheet", "Sales", "Order", "Sheet1"];
    const missingSheets = requiredSheets.filter(name => !wb.getWorksheet(name));
    if (missingSheets.length) throw new Error("Template missing required original sheets: " + missingSheets.join(", "));
    const master = wb.getWorksheet("Master_Sheet")!;
    const saleWs = wb.getWorksheet("Sales")!;
    // Materialize imported shared formulas before updating stock cells; otherwise
    // ExcelJS can leave cloned formulas without a master when G cells are replaced.
    for (let r = 2; r <= master.rowCount; r++) {
      const cell = master.getCell(r, 7);
      if (cell.value && typeof cell.value === "object" &&
          ("formula" in cell.value || "sharedFormula" in cell.value)) {
        cell.value = { formula: `F${r}-E${r}` };
      }
    }
    const masterRows = new Map<string, number>();
    for (let r = 2; r <= master.rowCount; r++) {
      const key = normalize(master.getCell(r, 2).value);
      if (key) masterRows.set(key, r);
    }
    const today = new Date();
    master.getCell(1, 16).value = "Barcode";
    master.getColumn(9).width = 20;
    master.getColumn(9).numFmt = "dd/mm/yyyy";
    master.getColumn(16).width = 22;
    master.getColumn(16).numFmt = "@";
    for (const p of activeProducts) {
      let row = masterRows.get(normalize(p.name));
      if (!row) {
        row = 2;
        while (row <= master.rowCount && normalize(master.getCell(row, 2).value)) row++;
        if (row > master.rowCount) row = master.rowCount + 1;
        copyRowStyle(master, Math.max(2, row - 1), row, 16);
        master.getCell(row, 8).value = { formula: "IF(G" + row + "<K" + row + ",\"⚠️ ဆေးဝယ်ရန်\",IF(G" + row + "=K" + row + ",\"🟡 ကွက်တိ\",\"✅ အဆင်ပြေ\"))" };
        master.getCell(row, 10).value = { formula: "IF(I" + row + "=\"\",\"\",IF(I" + row + "<TODAY(),\"❌ EXPIRED\",IF(I" + row + "<=TODAY()+90,\"⚠️ EXPIRING SOON\",\"✅ OK\")))" };
        master.getCell(row, 14).value = { formula: "G" + row + "-K" + row };
        masterRows.set(normalize(p.name), row);
      }
      const bs = (batchesByProduct.get(p.id) ?? []).filter((b: any) => Number(b.qty) > 0);
      const qty = bs.reduce((sum: number, b: any) => sum + Number(b.qty || 0), 0);
      const latest = [...bs].sort((a: any, b: any) => String(b.updated_at).localeCompare(String(a.updated_at)))[0];
      const expiryBatch = [...bs].filter((b: any) => b.expiry_date).sort((a: any, b: any) => String(a.expiry_date).localeCompare(String(b.expiry_date)))[0];
      const supplier = latest ? supplierById.get(latest.supplier_id) : null;
      master.getCell(row, 1).value = row - 1;
      master.getCell(row, 2).value = p.name;
      if (latest?.buying_cost != null) master.getCell(row, 3).value = Number(latest.buying_cost);
      if (latest?.selling_price != null) master.getCell(row, 4).value = Number(latest.selling_price);
      master.getCell(row, 7).value = qty;
      const expiryCell = master.getCell(row, 9);
      expiryCell.value = excelDate(expiryBatch?.expiry_date ?? null);
      expiryCell.numFmt = "dd/mm/yyyy";
      master.getCell(row, 11).value = Number(p.min_stock ?? 0);
      master.getCell(row, 12).value = supplier?.name ?? latest?.supplier_name_snapshot ?? "";
      master.getCell(row, 15).value = supplier?.phone ?? "";
      const barcodeCell = master.getCell(row, 16);
      barcodeCell.value = p.barcode == null ? "" : String(p.barcode);
      barcodeCell.numFmt = "@";
      // Preserve the user's ရောင်း (E), Opening Stock (F), Remark (M), and formula cells H/J/N.
    }
    const mirror = wb.getWorksheet("Sheet1");
    if (mirror) {
      // Materialize Sheet1 shared formulas too, before mirroring stock values.
      for (let r = 2; r <= mirror.rowCount; r++) {
        const cell = mirror.getCell(r, 7);
        if (cell.value && typeof cell.value === "object" &&
            ("formula" in cell.value || "sharedFormula" in cell.value)) {
          cell.value = { formula: `F${r}-E${r}` };
        }
      }
      mirror.getCell(1, 16).value = "Barcode";
      mirror.getColumn(9).width = 20;
      mirror.getColumn(9).numFmt = "dd/mm/yyyy";
      mirror.getColumn(16).width = 22;
      mirror.getColumn(16).numFmt = "@";
      for (const p of activeProducts) {
        const row = masterRows.get(normalize(p.name));
        if (!row) continue;
        for (const c of [1,2,3,4,7,9,11,12,15,16]) mirror.getCell(row,c).value = master.getCell(row,c).value;
        mirror.getCell(row,9).numFmt = "dd/mm/yyyy";
        mirror.getCell(row,16).numFmt = "@";
      }
    }
    // Preserve the original Sales rows but repair only the owner-approved B/D formulas.
    for (let r = 2; r <= saleWs.rowCount; r++) {
      writeFormula(saleWs.getCell(r, 2), `IFERROR(INDEX(Master_Sheet!$A:$A,MATCH(A${r},Master_Sheet!$B:$B,0)),"မတွေ့ပါ")`);
      writeFormula(saleWs.getCell(r, 4), `IFERROR(VLOOKUP(A${r},Master_Sheet!$B:$D,3,FALSE),0)`);
    }
    const saleLines = saleItems.filter((i: any) => salesById.has(i.sale_id)).sort((a: any,b: any) => String(a.created_at).localeCompare(String(b.created_at)));
    let saleRow = 2;
    while (saleRow <= saleWs.rowCount && saleWs.getCell(saleRow,1).value) saleRow++;
    for (const item of saleLines) {
      const p: any = productById.get(item.product_id);
      if (!p) continue;
      if (saleRow > saleWs.rowCount) copyRowStyle(saleWs, Math.max(2, saleRow - 1), saleRow, 5);
      saleWs.getCell(saleRow,1).value = p.name;
      writeFormula(saleWs.getCell(saleRow,2), `IFERROR(INDEX(Master_Sheet!$A:$A,MATCH(A${saleRow},Master_Sheet!$B:$B,0)),"မတွေ့ပါ")`);
      saleWs.getCell(saleRow,3).value = Number(item.qty);
      saleWs.getCell(saleRow,4).value = Number(item.unit_price);
      writeFormula(saleWs.getCell(saleRow,5), `C${saleRow}*D${saleRow}`);
      saleRow++;
    }

    const batchWs = ensureSheet(wb, "Batch_Details", ["Product ID","Product Name","Batch ID","Batch Qty","Buying Cost","Sale Price","Expiry Date","Expiry Status","Supplier","Supplier Phone","Last Updated"]);
    if (batchWs.rowCount > 1) batchWs.spliceRows(2, batchWs.rowCount - 1);
    batchWs.getColumn(7).width = 20;
    batchWs.getColumn(7).numFmt = "dd/mm/yyyy";
    for (const b of activeBatches) {
      const p: any = productById.get(b.product_id); if (!p) continue;
      const s: any = supplierById.get(b.supplier_id);
      const row = batchWs.addRow([p.id,p.name,b.id,Number(b.qty),b.buying_cost == null ? null : Number(b.buying_cost),b.selling_price == null ? null : Number(b.selling_price),excelDate(b.expiry_date),expiryStatus(b.expiry_date),s?.name ?? b.supplier_name_snapshot ?? "",s?.phone ?? "",b.updated_at]);
      row.getCell(7).numFmt = "dd/mm/yyyy";
    }
    const purchaseWs = ensureSheet(wb, "Purchase_Details", ["Purchase Date","Purchase ID","Supplier","Product Name","Batch ID","Quantity","Unit Cost","Line Total"]);
    if (purchaseWs.rowCount > 1) purchaseWs.spliceRows(2, purchaseWs.rowCount - 1);
    const purchaseById = new Map(purchaseHeaders.filter((h: any) => !h.deleted_at).map((h: any) => [h.id,h]));
    for (const item of purchaseItems) {
      const h: any = purchaseById.get(item.purchase_id); const p: any = productById.get(item.product_id);
      if (!h || !p) continue;
      const s: any = supplierById.get(h.supplier_id);
      purchaseWs.addRow([h.created_at,h.id,s?.name ?? h.supplier_name_snapshot ?? "",p.name,item.batch_id,Number(item.qty),Number(item.cost),Number(item.qty)*Number(item.cost)]);
    }
    const orderWs = wb.getWorksheet("Order");
    if (orderWs && orderWs.getCell(1,1).value === "Product Name") {
      const suggestions = activeProducts.filter((p: any) => {
        const stock = (batchesByProduct.get(p.id) ?? []).filter((b: any) => !b.deleted_at).reduce((n: number,b: any)=>n+Number(b.qty||0),0);
        return stock <= Number(p.min_stock ?? 0);
      }).map((p: any) => {
        const bs = batchesByProduct.get(p.id) ?? [];
        const latest = [...bs].sort((a: any,b: any)=>String(b.updated_at).localeCompare(String(a.updated_at)))[0];
        return [p.name, latest?.supplier_name_snapshot ?? supplierById.get(latest?.supplier_id)?.name ?? ""];
      });
      if (orderWs.rowCount > 1) orderWs.spliceRows(2, orderWs.rowCount - 1);
      suggestions.forEach((row: any[]) => orderWs.addRow(row));
    }

    const bytes = new Uint8Array(await wb.xlsx.writeBuffer());
    const hash = await sha256(bytes);
    const now = new Date();
    const myanmarNow = new Date(now.getTime() + 390 * 60 * 1000);
    const day = myanmarNow.toISOString().slice(0,10);
    const timestamp = now.toISOString().replace(/[-:]/g,"").replace(/\\.\\d{3}Z$/,"Z");
    const path = `${pharmacyId}/exports/Hein_Pharmacy_${timestamp}.xlsx`;
    const { error: uploadError } = await admin.storage.from(BUCKET).upload(path, bytes, { contentType: MIME, upsert: false });
    if (uploadError) throw uploadError;
    const { data: previous } = await admin.from("excel_export_runs").select("version").eq("pharmacy_id",pharmacyId).eq("export_date",day).order("version",{ascending:false}).limit(1).maybeSingle();
    const version = Number(previous?.version ?? 0) + 1;
    const { data: run, error: logError } = await admin.from("excel_export_runs").insert({
      pharmacy_id:pharmacyId, export_date:day, version, storage_path:path, status:"started",
      products_count:activeProducts.length, sale_lines_count:saleLines.length,
      purchase_lines_count:purchaseItems.length, batch_lines_count:activeBatches.length,
      file_sha256:hash, created_by:userId,
    }).select("id").single();
    if (logError || !run) throw logError ?? new Error("Could not create export audit row");
    auditRunId = run.id;
    const { error: latestError } = await admin.storage.from(BUCKET).upload(`${pharmacyId}/latest.xlsx`,bytes,{contentType:MIME,upsert:true});
    if (latestError) throw latestError;
    const { error: completeError } = await admin.from("excel_export_runs")
      .update({status:"completed",completed_at:now.toISOString()}).eq("id",run.id);
    if (completeError) throw completeError;
    return json({ success:true, path, latest_path:`${pharmacyId}/latest.xlsx`, sha256:hash, products:activeProducts.length, sales:saleLines.length, purchases:purchaseItems.length, batches:activeBatches.length });
  } catch (error) {
    console.error("excel-sync failure", error);
    if (auditRunId && auditAdmin) {
      const message = error instanceof Error ? error.message : "Excel export failed";
      try {
        await auditAdmin.from("excel_export_runs")
          .update({ status: "failed", error_message: message.slice(0, 2000) })
          .eq("id", auditRunId);
      } catch (auditError) {
        console.error("excel-sync audit failure update failed", auditError);
      }
    }
    return json({ error: error instanceof Error ? error.message : "Excel export failed" }, 500);
  }
});
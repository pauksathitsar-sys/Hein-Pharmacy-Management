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

function isHeinCode(value: string): boolean {
  return /^HEIN-[A-Z0-9]{12}$/i.test(value.trim());
}
function cleanBarcodeValues(input: unknown): string[] {
  const raw = String(input ?? "").trim();
  if (!raw) return [];
  const found: string[] = [];
  const add = (value: string) => {
    const cleaned = value.trim();
    if (cleaned && !found.includes(cleaned)) found.push(cleaned);
  };
  const parts = raw.split(/[\r\n\u001d\u000b\u001e\u001f]+/).map(v => v.trim()).filter(Boolean);
  for (const original of parts) {
    const line = original.replace(/^\]C1(?=01?\d)/, "");
    for (const match of line.matchAll(/01(\d{14})/g)) add(match[1]);
    for (const match of line.matchAll(/GTIN(?:\s*NO)?\s*[:：]?\s*(\d{8,14})/gi)) add(match[1]);
    if (/^\d{8,14}$/.test(line)) add(line);
    if (/^\]C1\d{8,14}$/.test(original)) add(original.slice(3));
    if (parts.length === 1 && /^[A-Za-z0-9][A-Za-z0-9_-]{3,31}$/.test(line) && !/^\d+$/.test(line)) add(line);
  }
  return found;
}
function normalizeTemplateDate(value: unknown) {
  if (value instanceof Date && !Number.isNaN(value.getTime())) {
    return new Date(Date.UTC(value.getUTCFullYear(), value.getUTCMonth(), value.getUTCDate()));
  }
  if (typeof value === "number" && Number.isFinite(value)) return value;
  const text = String(value ?? "").trim();
  if (!text) return null;
  const dmy = text.match(/^(\d{1,2})[\/.-](\d{1,2})[\/.-](\d{4})$/);
  if (dmy) {
    const day = Number(dmy[1]), month = Number(dmy[2]), year = Number(dmy[3]);
    const parsed = new Date(Date.UTC(year, month - 1, day));
    if (parsed.getUTCFullYear() === year && parsed.getUTCMonth() === month - 1 && parsed.getUTCDate() === day) return parsed;
    return value;
  }
  const iso = text.match(/^(\d{4})-(\d{1,2})-(\d{1,2})$/);
  if (iso) return excelDate(text);
  return value;
}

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
function applyMyanmarFont(ws: any, maxCol: number) {
  for (let r = 1; r <= ws.rowCount; r++) {
    for (let c = 1; c <= maxCol; c++) {
      const cell = ws.getCell(r, c);
      cell.font = { ...(cell.font ?? {}), name: "Pyidaungsu" };
    }
  }
}
function copyRowStyle(ws: any, sourceRow: number, targetRow: number, maxCol: number) {
  const src = ws.getRow(sourceRow), dst = ws.getRow(targetRow);
  dst.height = src.height;
  for (let c = 1; c <= maxCol; c++) cloneStyle(src.getCell(c), dst.getCell(c));
}
function applyMasterNumberFormats(ws: any, barcodeColumn = 16) {
  const formats: Record<number, string> = {
    1: "0", 2: "@", 3: "#,##0.##", 4: "#,##0.##", 5: "#,##0.##",
    6: "#,##0.##", 7: "#,##0.##", 8: "@", 9: "dd/mm/yyyy",
    10: "@", 11: "#,##0.##", 12: "@", 13: "@", 14: "#,##0.##", 15: "@"
  };
  formats[barcodeColumn] = "@";
  for (let r = 2; r <= ws.rowCount; r++) {
    for (const [column, format] of Object.entries(formats)) ws.getCell(r, Number(column)).numFmt = format;
  }
}
function applyMasterLayout(ws: any) {
  const widths = [12,42,18,18,14,18,16,24,28,24,14,24,22,16,20,32];
  widths.forEach((width, index) => { ws.getColumn(index + 1).width = width; });
  ws.getColumn(9).width = 28;
  ws.getColumn(9).hidden = false;
  ws.getColumn(9).numFmt = "dd/mm/yyyy";
  ws.getColumn(9).alignment = { ...(ws.getColumn(9).alignment ?? {}), horizontal: "center", vertical: "middle" };
  ws.getColumn(16).numFmt = "@";
  ws.getColumn(16).alignment = { ...(ws.getColumn(16).alignment ?? {}), wrapText: true, vertical: "top" };
}
function writeFormula(cell: any, formula: string) { cell.value = { formula }; }
function excelDate(dateText: string | null) {
  if (!dateText) return null;
  const [y, m, d] = dateText.split("-").map(Number);
  return new Date(Date.UTC(y, m - 1, d));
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
    const cronSecret = Deno.env.get("EXCEL_SYNC_CRON_SECRET");
    const isScheduled = !!cronSecret && req.headers.get("x-excel-cron-secret") === cronSecret;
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
    const [expenses, stockMovements, stockAdjustments, devices, syncOperations, monthlyClosings] = await Promise.all([
      allRows(admin, "expenses", "id,category,amount,description,created_at,updated_at,deleted_at", pharmacyId),
      allRows(admin, "stock_movements", "id,product_id,batch_id,kind,qty,created_at,device_id,operation_id", pharmacyId),
      allRows(admin, "stock_adjustments", "id,product_id,system_qty,counted_qty,difference,reason,created_at,device_id,operation_id", pharmacyId),
      allRows(admin, "devices", "id,label,platform,last_seen_at,created_at", pharmacyId),
      (async () => {
        const rows: any[] = [];
        for (let from = 0; ; from += 1000) {
          const { data, error } = await admin.from("sync_operations")
            .select("operation_id,device_id,entity_type,entity_id,operation,status,created_at")
            .eq("pharmacy_id", pharmacyId).order("created_at", { ascending: true }).range(from, from + 999);
          if (error) throw new Error("sync_operations: " + error.message);
          rows.push(...(data ?? []));
          if (!data || data.length < 1000) break;
        }
        return rows;
      })(),
      allRows(admin, "monthly_closings", "id,period_start,period_end,closed_at,status,summary,export_version,reopen_reason", pharmacyId),
    ]);
    // Patient data is sensitive: include it only for an explicitly signed-in pharmacy owner.
    // Scheduled exports and staff exports intentionally omit all patient information.
    const canExportPatientRecords = !isScheduled && member?.role === "owner";
    let patientRecords: any[] = [];
    let patientVisits: any[] = [];
    let patientMedications: any[] = [];
    if (canExportPatientRecords) {
      [patientRecords, patientVisits, patientMedications] = await Promise.all([
        allRows(admin, "patients", "id,patient_code,full_name,age,date_of_birth,gender,phone,address,general_note,consent_recorded,created_at,archived_at", pharmacyId),
        allRows(admin, "patient_visits", "id,patient_id,visit_date,symptoms_or_request,doctor_instructions,general_note", pharmacyId),
        allRows(admin, "patient_medications", "id,patient_id,visit_id,medicine_name,quantity,dosage,instructions,created_at", pharmacyId),
      ]);
      patientRecords = patientRecords.filter((p: any) => !p.archived_at);
    }
    const activeExpenses = expenses.filter((e: any) => !e.deleted_at);
    const { data: pharmacyInfo, error: pharmacyInfoError } = await admin.from("pharmacies")
      .select("name,timezone,created_at").eq("id", pharmacyId).single();
    if (pharmacyInfoError) throw new Error("pharmacies: " + pharmacyInfoError.message);
    const closingIds = monthlyClosings.map((c: any) => c.id);
    let closingStock: any[] = [];
    if (closingIds.length) {
      for (let from = 0; ; from += 1000) {
        const { data, error } = await admin.from("monthly_closing_stock")
          .select("closing_id,product_id,batch_id,product_name,quantity,unit_cost,stock_value,expiry_date,supplier_name")
          .in("closing_id", closingIds).range(from, from + 999);
        if (error) throw new Error("monthly_closing_stock: " + error.message);
        closingStock.push(...(data ?? []));
        if (!data || data.length < 1000) break;
      }
    }
    const productBarcodes = await allRows(admin, "product_barcodes", "id,product_id,barcode,kind,created_at", pharmacyId);
    const activeProducts = products.filter((p: any) => !p.deleted_at);
    const activeBatches = batches.filter((b: any) => !b.deleted_at);
    const productById = new Map(activeProducts.map((p: any) => [p.id, p]));
    const barcodesByProduct = new Map<string, string[]>();
    for (const item of productBarcodes) {
      const values = cleanBarcodeValues(item.barcode);
      if (!values.length || !productById.has(item.product_id)) continue;
      const list = barcodesByProduct.get(item.product_id) ?? [];
      for (const value of values) if (!list.includes(value)) list.push(value);
      barcodesByProduct.set(item.product_id, list);
    }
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
    // ExcelJS shared-formula clones depend on their original master cell.
    // Cloud sync replaces Master_Sheet column G with stock quantities, which can
    // overwrite that master and make writeBuffer fail. Materialize the existing
    // G formulas as independent equivalent formulas before any stock values change.
    for (const ws of [master, wb.getWorksheet("Sheet1")!]) {
      for (let r = 2; r <= ws.rowCount; r++) {
        const cell = ws.getCell(r, 7);
        const value = cell.value as any;
        if (value && typeof value === "object" &&
            ("formula" in value || "sharedFormula" in value)) {
          cell.value = { formula: `F${r}-E${r}` };
        }
      }
    }
    // Export Barcode in the unused P column without changing the existing A:O table.
    master.getCell(1, 16).value = "Barcode";
    master.getCell(1, 17).value = "HeinCode";
    cloneStyle(master.getCell(1, 15), master.getCell(1, 16));
    cloneStyle(master.getCell(1, 15), master.getCell(1, 17));
    master.getColumn(17).width = 24;
    master.getColumn(17).numFmt = "@";
    master.getColumn(17).alignment = { wrapText: true, vertical: "top" };
    applyMasterLayout(master);
    master.getColumn(1).numFmt = "0";
    master.getColumn(1).alignment = { ...(master.getColumn(1).alignment ?? {}), horizontal: "center" };
    const masterRows = new Map<string, number>();
    const templateBarcodesByProduct = new Map<string, string[]>();
    const templateExpiryByProduct = new Map<string, unknown>();
    for (let r = 2; r <= master.rowCount; r++) {
      const key = normalize(master.getCell(r, 2).value);
      if (key) {
        masterRows.set(key, r);
        templateExpiryByProduct.set(key, master.getCell(r, 9).value);
        const existing = master.getCell(r, 16).value;
        const originalValues = String(existing ?? "").split(/[\r\n]+/).map(v => v.trim()).filter(Boolean);
        if (originalValues.length) templateBarcodesByProduct.set(key, [...new Set(originalValues)]);
        cloneStyle(master.getCell(r, 15), master.getCell(r, 16));
      }
    }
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
      master.getCell(row, 1).numFmt = "0";
      master.getCell(row, 1).alignment = { ...(master.getCell(row, 1).alignment ?? {}), horizontal: "center" };
      master.getCell(row, 2).value = p.name;
      if (latest?.buying_cost != null) master.getCell(row, 3).value = Number(latest.buying_cost);
      if (latest?.selling_price != null) master.getCell(row, 4).value = Number(latest.selling_price);
      master.getCell(row, 7).value = qty;
      const expiryCell = master.getCell(row, 9);
      // A missing live batch expiry must never erase a date from the uploaded master.
      const liveExpiry = expiryBatch?.expiry_date ? excelDate(expiryBatch.expiry_date) : null;
      const templateExpiry = normalizeTemplateDate(templateExpiryByProduct.get(normalize(p.name)));
      expiryCell.value = (liveExpiry ?? templateExpiry) as any;
      expiryCell.numFmt = "dd/mm/yyyy";
      expiryCell.alignment = { ...(expiryCell.alignment ?? {}), horizontal: "center", vertical: "middle" };
      const barcodeCell = master.getCell(row, 16);
      const savedBarcodes = [...(templateBarcodesByProduct.get(normalize(p.name)) ?? [])];
      const dbBarcodes = [...(barcodesByProduct.get(p.id) ?? []), ...cleanBarcodeValues(p.barcode)];
      const heinCodes = dbBarcodes.filter(isHeinCode);
      const manufacturerCodes = dbBarcodes.filter(value => !isHeinCode(value));
      for (const value of manufacturerCodes) if (!savedBarcodes.includes(value)) savedBarcodes.push(value);
      barcodeCell.value = savedBarcodes.filter(value => !isHeinCode(value)).join("\n");
      const heinCell = master.getCell(row, 17);
      heinCell.value = [...new Set([...savedBarcodes.filter(isHeinCode), ...heinCodes])].join("\n");
      heinCell.numFmt = "@";
      heinCell.alignment = { ...(heinCell.alignment ?? {}), wrapText: true, vertical: "top" };
      barcodeCell.numFmt = "@";
      barcodeCell.alignment = { ...(barcodeCell.alignment ?? {}), wrapText: true, vertical: "top" };
      if (savedBarcodes.length > 1) master.getRow(row).height = Math.max(master.getRow(row).height ?? 15, 30);
      master.getCell(row, 11).value = Number(p.min_stock ?? 0);
      master.getCell(row, 12).value = supplier?.name ?? latest?.supplier_name_snapshot ?? "";
      master.getCell(row, 15).value = supplier?.phone ?? "";
      // Preserve user's ရောင်း (E), Opening Stock (F), Remark (M), and formula cells H/J/N.
    }
    // Keep the uploaded workbook table definitions intact. ExcelJS 4.4 can throw
    // when changing ref on imported tables whose internal rows model is absent.
    const mirror = wb.getWorksheet("Sheet1");
    if (mirror) {
      // Sheet1 already uses column P ("Column1") in its imported table.
      // Keep it intact and add Barcode in the next free column, Q.
      mirror.getCell(1, 17).value = "Barcode";
      mirror.getCell(1, 18).value = "HeinCode";
      cloneStyle(mirror.getCell(1, 15), mirror.getCell(1, 17));
      cloneStyle(mirror.getCell(1, 15), mirror.getCell(1, 18));
      mirror.getColumn(17).width = 32;
      mirror.getColumn(18).width = 24;
      mirror.getColumn(17).numFmt = "@";
      mirror.getColumn(18).numFmt = "@";
      for (let r = 2; r <= mirror.rowCount; r++) {
        cloneStyle(mirror.getCell(r, 15), mirror.getCell(r, 17));
        cloneStyle(mirror.getCell(r, 15), mirror.getCell(r, 18));
      }
      mirror.getColumn(1).numFmt = "0";
      mirror.getColumn(1).alignment = { ...(mirror.getColumn(1).alignment ?? {}), horizontal: "center" };
      for (const p of activeProducts) {
        const row = masterRows.get(normalize(p.name));
        if (!row) continue;
        for (const c of [1,2,3,4,7,9,11,12,15]) mirror.getCell(row,c).value = master.getCell(row,c).value;
        mirror.getCell(row,17).value = master.getCell(row,16).value;
        mirror.getCell(row,18).value = master.getCell(row,17).value;
        mirror.getCell(row, 9).numFmt = "dd/mm/yyyy";
        mirror.getCell(row, 17).numFmt = "@";
        mirror.getCell(row, 18).numFmt = "@";
        mirror.getCell(row, 17).alignment = { ...(mirror.getCell(row, 17).alignment ?? {}), wrapText: true, vertical: "top" };
        mirror.getCell(row, 18).alignment = { ...(mirror.getCell(row, 18).alignment ?? {}), wrapText: true, vertical: "top" };
      }
    }
    applyMasterNumberFormats(master, 16);
    if (mirror) applyMasterNumberFormats(mirror, 17);
    master.getColumn(17).numFmt = "@";
    if (mirror) mirror.getColumn(18).numFmt = "@";
    applyMyanmarFont(master, 17);
    if (mirror) applyMyanmarFont(mirror, 18);
    // Do not resize imported table refs; preserve the template table metadata.
    for (let r = 2; r <= saleWs.rowCount; r++) {
      writeFormula(saleWs.getCell(r, 2), `IFERROR(INDEX(Master_Sheet!$A:$A,MATCH(A${r},Master_Sheet!$B:$B,0)),\"မတွေ့ပါ\")`);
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
      writeFormula(saleWs.getCell(saleRow,2), `IFERROR(INDEX(Master_Sheet!$A:$A,MATCH(A${saleRow},Master_Sheet!$B:$B,0)),\"မတွေ့ပါ\")`);
      saleWs.getCell(saleRow,3).value = Number(item.qty);
      saleWs.getCell(saleRow,4).value = Number(item.unit_price);
      writeFormula(saleWs.getCell(saleRow,5), `C${saleRow}*D${saleRow}`);
      saleRow++;
    }
    // Sales data remains in worksheet cells; avoid mutating imported ExcelJS table refs.

    // Rebuild Batch_Details from scratch so old template columns, merged cells,
    // and stale table metadata cannot shift or stack the new 12-column data.
    const oldBatchWs = wb.getWorksheet("Batch_Details");
    if (oldBatchWs) wb.removeWorksheet(oldBatchWs.id);
    const batchHeaders = ["Product ID","Product Name","Batch ID","Batch Qty","Buying Cost","Sale Price","Expiry Date","Expiry Status","Supplier","Supplier Phone","Last Updated","Barcode","HeinCode"];
    const batchWs = wb.addWorksheet("Batch_Details");
    batchWs.addRow(batchHeaders);
    batchWs.getRow(1).font = { name: "Pyidaungsu", bold: true, color: { argb: "FFFFFFFF" } };
    batchWs.getRow(1).fill = { type: "pattern", pattern: "solid", fgColor: { argb: "FF43A047" } };
    batchWs.views = [{ state: "frozen", ySplit: 1 }];
    batchWs.autoFilter = { from: "A1", to: "M1" };
    [38,28,38,14,16,16,18,22,24,18,24,32,24].forEach((width: number, i: number) => batchWs.getColumn(i + 1).width = width);
    batchWs.getColumn(7).numFmt = "dd/mm/yyyy";
    batchWs.getColumn(12).numFmt = "@";
    batchWs.getColumn(13).numFmt = "@";
    for (const b of activeBatches) {
      const p: any = productById.get(b.product_id); if (!p) continue;
      const s: any = supplierById.get(b.supplier_id);
      const batchBarcodes = [...(barcodesByProduct.get(p.id) ?? [])];
      const productCodes = cleanBarcodeValues(p.barcode);
      const heinCodes = productCodes.filter(isHeinCode);
      for (const value of productCodes.filter(value => !isHeinCode(value))) if (!batchBarcodes.includes(value)) batchBarcodes.unshift(value);
      const batchRow = batchWs.addRow([
        p.id, p.name, b.id, Number(b.qty),
        b.buying_cost == null ? null : Number(b.buying_cost),
        b.selling_price == null ? null : Number(b.selling_price),
        excelDate(b.expiry_date), expiryStatus(b.expiry_date),
        s?.name ?? b.supplier_name_snapshot ?? "",
        s?.phone ?? "", b.updated_at, batchBarcodes.filter(value => !isHeinCode(value)).join("\n"),
        heinCodes.join("\n")
      ]);
      batchRow.getCell(7).numFmt = "dd/mm/yyyy";
      batchRow.getCell(12).numFmt = "@";
      batchRow.getCell(13).numFmt = "@";
      batchRow.getCell(12).alignment = { wrapText: true, vertical: "top" };
      batchRow.getCell(13).alignment = { wrapText: true, vertical: "top" };
      if (batchBarcodes.length > 1) batchRow.height = 30;
    }
    applyMyanmarFont(batchWs, 13);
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

    // Business operations and finance exports. Customer records are not exported:
    // the current schema has no customers table and sales have no customer reference.
    const expenseWs = ensureSheet(wb, "Expenses", ["Expense Date","Category","Amount","Description","Last Updated"]);
    if (expenseWs.rowCount > 1) expenseWs.spliceRows(2, expenseWs.rowCount - 1);
    for (const e of activeExpenses) expenseWs.addRow([e.created_at,e.category,Number(e.amount ?? 0),e.description ?? "",e.updated_at]);
    expenseWs.getColumn(1).numFmt = "dd/mm/yyyy hh:mm";
    expenseWs.getColumn(3).numFmt = "#,##0.00";
    [22,24,16,48,22].forEach((w: number,i: number)=>expenseWs.getColumn(i+1).width=w);
    applyMyanmarFont(expenseWs,5);

    const saleItemsBySale = new Map<string, any[]>();
    for (const item of saleLines) {
      const list = saleItemsBySale.get(item.sale_id) ?? [];
      list.push(item); saleItemsBySale.set(item.sale_id,list);
    }
    const daily = new Map<string, {date:string; receipts:number; sales:number; profit:number; expenses:number}>();
    const dayKey = (value: string) => new Date(new Date(value).getTime() + 390 * 60 * 1000).toISOString().slice(0,10);
    for (const sale of salesById.values() as any) {
      const key = dayKey(sale.created_at);
      const row = daily.get(key) ?? {date:key,receipts:0,sales:0,profit:0,expenses:0};
      row.receipts += 1;
      row.sales += Number(sale.total ?? 0);
      const items = saleItemsBySale.get(sale.id) ?? [];
      const calculatedProfit = items.reduce((sum: number,item: any)=>sum + Number(item.qty ?? 0) * (Number(item.unit_price ?? 0) - Number(item.unit_cost ?? 0)),0);
      row.profit += sale.profit == null ? calculatedProfit : Number(sale.profit);
      daily.set(key,row);
    }
    for (const e of activeExpenses) {
      const key = dayKey(e.created_at);
      const row = daily.get(key) ?? {date:key,receipts:0,sales:0,profit:0,expenses:0};
      row.expenses += Number(e.amount ?? 0);
      daily.set(key,row);
    }
    const plWs = ensureSheet(wb, "Profit_Loss_Daily", ["Date","Receipt Count","Sales Revenue","Gross Profit","Expenses","Net Profit"]);
    if (plWs.rowCount > 1) plWs.spliceRows(2, plWs.rowCount - 1);
    for (const row of [...daily.values()].sort((a,b)=>a.date.localeCompare(b.date))) {
      plWs.addRow([excelDate(row.date),row.receipts,row.sales,row.profit,row.expenses,row.profit-row.expenses]);
    }
    plWs.getColumn(1).numFmt = "dd/mm/yyyy";
    for (const c of [3,4,5,6]) plWs.getColumn(c).numFmt = "#,##0.00";
    [16,16,20,20,20,20].forEach((w: number,i: number)=>plWs.getColumn(i+1).width=w);
    applyMyanmarFont(plWs,6);

    const profitDetailWs = ensureSheet(wb, "Sales_Profit_Details", ["Sale Date","Receipt Number","Product","Quantity","Unit Price","Unit Cost","Revenue","Cost","Gross Profit","Device"]);
    if (profitDetailWs.rowCount > 1) profitDetailWs.spliceRows(2, profitDetailWs.rowCount - 1);
    const deviceById = new Map(devices.map((d: any)=>[d.id,d]));
    const saleById = new Map((sales as any[]).map((s: any)=>[s.id,s]));
    for (const item of saleLines) {
      const sale: any = saleById.get(item.sale_id);
      const p: any = productById.get(item.product_id);
      if (!sale || !p) continue;
      const qty = Number(item.qty ?? 0), price = Number(item.unit_price ?? 0), cost = Number(item.unit_cost ?? 0);
      const device: any = deviceById.get(sale.device_id);
      profitDetailWs.addRow([sale.created_at,sale.receipt_number ?? "",p.name,qty,price,cost,qty*price,qty*cost,qty*(price-cost),device?.label ?? ""]);
    }
    profitDetailWs.getColumn(1).numFmt = "dd/mm/yyyy hh:mm";
    for (const c of [5,6,7,8,9]) profitDetailWs.getColumn(c).numFmt = "#,##0.00";
    [22,20,32,14,16,16,18,18,18,22].forEach((w: number,i: number)=>profitDetailWs.getColumn(i+1).width=w);
    applyMyanmarFont(profitDetailWs,10);

    const supplierWs = ensureSheet(wb, "Suppliers", ["Supplier","Phone","Address","Note","Created","Updated"]);
    if (supplierWs.rowCount > 1) supplierWs.spliceRows(2, supplierWs.rowCount - 1);
    for (const s of suppliers) supplierWs.addRow([s.name,s.phone ?? "",s.address ?? "",s.note ?? "",s.created_at,s.updated_at]);
    supplierWs.getColumn(5).numFmt = "dd/mm/yyyy";
    supplierWs.getColumn(6).numFmt = "dd/mm/yyyy";
    [30,20,40,42,18,18].forEach((w: number,i: number)=>supplierWs.getColumn(i+1).width=w);
    applyMyanmarFont(supplierWs,6);

    if (canExportPatientRecords) {
      const patientById = new Map(patientRecords.map((p: any) => [p.id, p]));
      const patientWs = ensureSheet(wb, "Patient_Records", ["Patient ID","Patient Code","Name","Age","Date of Birth","Gender","Phone","Address","General Note","Consent Recorded","Registered"]);
      if (patientWs.rowCount > 1) patientWs.spliceRows(2, patientWs.rowCount - 1);
      for (const p of patientRecords) {
        patientWs.addRow([p.id,p.patient_code,p.full_name,p.age ?? "",excelDate(p.date_of_birth),p.gender ?? "",p.phone ?? "",p.address ?? "",p.general_note ?? "",p.consent_recorded ? "Yes" : "No",p.created_at]);
      }
      patientWs.getColumn(5).numFmt = "dd/mm/yyyy";
      patientWs.getColumn(11).numFmt = "dd/mm/yyyy hh:mm";
      [38,18,30,10,16,18,20,38,42,18,22].forEach((w: number,i: number)=>patientWs.getColumn(i+1).width=w);
      applyMyanmarFont(patientWs,11);

      const visitWs = ensureSheet(wb, "Patient_Visits", ["Patient Code","Patient Name","Visit Date","Patient Report / Request","Doctor Instructions","General Note"]);
      if (visitWs.rowCount > 1) visitWs.spliceRows(2, visitWs.rowCount - 1);
      for (const v of patientVisits) {
        const p: any = patientById.get(v.patient_id);
        visitWs.addRow([p?.patient_code ?? "",p?.full_name ?? "",v.visit_date,v.symptoms_or_request ?? "",v.doctor_instructions ?? "",v.general_note ?? ""]);
      }
      visitWs.getColumn(3).numFmt = "dd/mm/yyyy hh:mm";
      [18,30,22,48,48,42].forEach((w: number,i: number)=>visitWs.getColumn(i+1).width=w);
      applyMyanmarFont(visitWs,6);

      const medicationWs = ensureSheet(wb, "Patient_Medications", ["Patient Code","Patient Name","Date","Medicine Name","Quantity","Dosage","Instructions"]);
      if (medicationWs.rowCount > 1) medicationWs.spliceRows(2, medicationWs.rowCount - 1);
      for (const m of patientMedications) {
        const p: any = patientById.get(m.patient_id);
        medicationWs.addRow([p?.patient_code ?? "",p?.full_name ?? "",m.created_at,m.medicine_name,m.quantity ?? "",m.dosage ?? "",m.instructions ?? ""]);
      }
      medicationWs.getColumn(3).numFmt = "dd/mm/yyyy hh:mm";
      [18,30,22,34,14,32,44].forEach((w: number,i: number)=>medicationWs.getColumn(i+1).width=w);
      applyMyanmarFont(medicationWs,7);
    }

    const movementWs = ensureSheet(wb, "Stock_Movements", ["Date","Product","Batch ID","Movement Type","Quantity","Device","Operation ID"]);
    if (movementWs.rowCount > 1) movementWs.spliceRows(2, movementWs.rowCount - 1);
    for (const m of stockMovements) {
      const p: any = productById.get(m.product_id), d: any = deviceById.get(m.device_id);
      movementWs.addRow([m.created_at,p?.name ?? "",m.batch_id ?? "",m.kind,Number(m.qty ?? 0),d?.label ?? "",m.operation_id ?? ""]);
    }
    movementWs.getColumn(1).numFmt = "dd/mm/yyyy hh:mm";
    [22,32,38,22,16,22,38].forEach((w: number,i: number)=>movementWs.getColumn(i+1).width=w);
    applyMyanmarFont(movementWs,7);

    const adjustmentWs = ensureSheet(wb, "Stock_Adjustments", ["Date","Product","System Qty","Counted Qty","Difference","Reason","Device","Operation ID"]);
    if (adjustmentWs.rowCount > 1) adjustmentWs.spliceRows(2, adjustmentWs.rowCount - 1);
    for (const a of stockAdjustments) {
      const p: any = productById.get(a.product_id), d: any = deviceById.get(a.device_id);
      adjustmentWs.addRow([a.created_at,p?.name ?? "",Number(a.system_qty ?? 0),Number(a.counted_qty ?? 0),Number(a.difference ?? 0),a.reason ?? "",d?.label ?? "",a.operation_id ?? ""]);
    }
    adjustmentWs.getColumn(1).numFmt = "dd/mm/yyyy hh:mm";
    [22,32,16,16,16,42,22,38].forEach((w: number,i: number)=>adjustmentWs.getColumn(i+1).width=w);
    applyMyanmarFont(adjustmentWs,8);

    const activityWs = ensureSheet(wb, "Activity_Log", ["Date","Entity Type","Entity ID","Operation","Status","Device"]);
    if (activityWs.rowCount > 1) activityWs.spliceRows(2, activityWs.rowCount - 1);
    for (const op of syncOperations) {
      const d: any = deviceById.get(op.device_id);
      activityWs.addRow([op.created_at,op.entity_type,op.entity_id,op.operation,op.status,d?.label ?? ""]);
    }
    activityWs.getColumn(1).numFmt = "dd/mm/yyyy hh:mm";
    [22,22,38,20,18,24].forEach((w: number,i: number)=>activityWs.getColumn(i+1).width=w);
    applyMyanmarFont(activityWs,6);

    const settingsWs = ensureSheet(wb, "App_Settings", ["Setting","Value"]);
    if (settingsWs.rowCount > 1) settingsWs.spliceRows(2, settingsWs.rowCount - 1);
    settingsWs.addRows([
      ["Pharmacy Name",pharmacyInfo.name ?? ""],["Timezone",pharmacyInfo.timezone ?? "Asia/Yangon"],
      ["Pharmacy ID",pharmacyId],["Export Generated At",new Date().toISOString()],
      ["Customer Module","Not available in current database schema"],
      ["Security Note","Passwords, access tokens and API secrets are intentionally excluded"]
    ]);
    settingsWs.getColumn(1).width=30; settingsWs.getColumn(2).width=62;
    applyMyanmarFont(settingsWs,2);

    const closingWs = ensureSheet(wb, "Monthly_Closings", ["Period Start","Period End","Closed At","Status","Export Version","Summary","Reopen Reason"]);
    if (closingWs.rowCount > 1) closingWs.spliceRows(2, closingWs.rowCount - 1);
    for (const c of monthlyClosings) closingWs.addRow([c.period_start,c.period_end,c.closed_at,c.status,c.export_version,JSON.stringify(c.summary ?? {}),c.reopen_reason ?? ""]);
    closingWs.getColumn(1).numFmt = "dd/mm/yyyy"; closingWs.getColumn(2).numFmt = "dd/mm/yyyy"; closingWs.getColumn(3).numFmt = "dd/mm/yyyy hh:mm";
    [16,16,22,18,16,60,42].forEach((w: number,i: number)=>closingWs.getColumn(i+1).width=w);
    applyMyanmarFont(closingWs,7);

    const closingStockWs = ensureSheet(wb, "Monthly_Closing_Stock", ["Closing ID","Product","Product ID","Batch ID","Quantity","Unit Cost","Stock Value","Expiry Date","Supplier"]);
    if (closingStockWs.rowCount > 1) closingStockWs.spliceRows(2, closingStockWs.rowCount - 1);
    for (const c of closingStock) closingStockWs.addRow([c.closing_id,c.product_name,c.product_id,c.batch_id,Number(c.quantity ?? 0),Number(c.unit_cost ?? 0),Number(c.stock_value ?? 0),excelDate(c.expiry_date),c.supplier_name ?? ""]);
    closingStockWs.getColumn(8).numFmt = "dd/mm/yyyy";
    for (const col of [6,7]) closingStockWs.getColumn(col).numFmt = "#,##0.00";
    [38,32,38,38,16,18,18,18,28].forEach((w: number,i: number)=>closingStockWs.getColumn(i+1).width=w);
    applyMyanmarFont(closingStockWs,9);

    const coverageWs = ensureSheet(wb, "Data_Coverage", ["Module","Export Status","Reason"]);
    if (coverageWs.rowCount > 1) coverageWs.spliceRows(2, coverageWs.rowCount - 1);
    coverageWs.addRows([
      ["Expenses","Included","Expenses table exported"],
      ["Profit and Loss","Included","Daily summary and per-sale-item profit detail exported"],
      ["Customers","Not available","No customer table or customer reference on sales in the current database"],
      ["Patient Records",canExportPatientRecords ? "Included" : "Excluded",canExportPatientRecords ? "Owner-authorized patient records exported to separate sheets" : "Patient data excluded from staff and scheduled exports"],
      ["App Settings","Partial","Pharmacy name and timezone exported; credentials and secrets excluded"],
      ["Activity Log","Included","Sync operation metadata exported without response payloads"]
    ]);
    [24,20,76].forEach((w: number,i: number)=>coverageWs.getColumn(i+1).width=w);
    applyMyanmarFont(coverageWs,3);

    const bytes = new Uint8Array(await wb.xlsx.writeBuffer());
    const hash = await sha256(bytes);
    const now = new Date();
    const myanmarNow = new Date(now.getTime() + 390 * 60 * 1000);
    const day = myanmarNow.toISOString().slice(0,10);
    const timestamp = now.toISOString().replace(/[-:]/g,"").replace(/\.\d{3}Z$/,"Z");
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

# Excel Cloud Sync deployment and validation

## Current status
Draft implementation only. The Supabase migration and Edge Function are in this branch; they have not been applied or deployed to production. The app Backup/Restore screen now has owner template upload and Cloud Excel generate/download actions.

## Workbook template
Use the supplied `Hein_Pharmacy_Cloud_Template.xlsx` as the initial template. It contains the four original worksheets in their original order, repaired Sales Code/Price formulas (approved by the owner), and the additional `Batch_Details` and `Purchase_Details` sheets. Only the approved Sales B/D formulas were changed among existing cells; the other original worksheet values were verified unchanged.

After the migration and function are deployed, sign in as pharmacy owner in the app:
1. Backup / Restore → **မူရင်း Excel ကို Cloud Template တင်ရန်** and select the template.
2. Backup / Restore → **Cloud Excel Update / Download** to generate and download a current workbook.
3. Confirm the generated workbook contains the expected products, batches, sales and purchase lines.

## Deploy prerequisites
- Apply `supabase/migrations/202611210001_excel_cloud_exports.sql` only after reviewing its private bucket and RLS policies.
- Deploy `supabase/functions/excel-sync/index.ts` with the Supabase URL, anon key and service role key supplied by the Edge Function environment. Never place the service-role key in Flutter or a workbook.
- Configure `EXCEL_SYNC_CRON_SECRET` as a secret for the Edge Function before enabling any scheduler.
- Test owner-only template upload and member-only export download with separate accounts.
- Confirm that storage paths are pharmacy scoped and that a member of one pharmacy cannot read another pharmacy's objects.

## Daily schedule
The required local run time is 23:59 Asia/Yangon, equivalent to 17:29 UTC. A production cron trigger is not included yet: it must be configured after the Edge Function secret is set, and should call the function once per active pharmacy. Do not schedule until the function is runtime-tested and the template has been uploaded.

## Validation gates
- Run Flutter analyze/build for Android and Windows after app integration.
- Runtime-test the Edge Function with a staging copy of the workbook; compare sheet order, cell styles, hidden columns, merged cells, named tables, and formulas before/after.
- Validate database totals and transaction row counts; verify retry behavior and that the latest pointer is only published after a complete successful export.
- Do not merge or deploy until these gates pass.

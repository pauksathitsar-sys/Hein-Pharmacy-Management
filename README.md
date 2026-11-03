# Hein Pharmacy Management

Android-first, offline-first Flutter pharmacy management app.

## Current starter scope
- Burmese / English toggle
- Dashboard with product, stock, low-stock and expiry counts
- Medicine list search
- Expiry and low-stock alerts
- SQLite local database

## Build
GitHub Actions workflow builds a debug APK on pushes to the `android` branch.
Open **Actions → Build Android APK** and download the artifact named `hein-pharmacy-debug-apk`.

## Important
This is an initial UI/database foundation. The Excel catalogue import, login, stock-in/out, sales, receipts, reports and release signing are still to be integrated. Verify imported stock and expiry details before real-world use.


Android build target: API 36. The GitHub Actions workflow installs the matching SDK platform before compiling the APK.

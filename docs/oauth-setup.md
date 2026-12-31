# DiskLens Cloud OAuth & S3 Setup Guide

`disklens-cloud` ships with **zero embedded rclone**. Direct connections talk straight to each provider's API using your own free OAuth client (or read-only S3 access keys), encrypted locally with AES-256-GCM backed by your OS keyring.

> **Important:** Redirect URI for OneDrive and Dropbox is `http://127.0.0.1:53682/`. Google Desktop apps accept loopback redirects on any port automatically.

## 1. Google Drive
1. Open [Google Cloud Console → APIs & Services](https://console.cloud.google.com/apis/credentials) and create/select a project.
2. Enable **Google Drive API**.
3. Configure **Google Auth Platform / OAuth consent screen**:
   - **Scope:** `https://www.googleapis.com/auth/drive.metadata.readonly`
   - **Internal** (Google Workspace) avoids token expiry.
   - **External → Testing:** add your Gmail address(es) under **Test users** (up to 100 users, no verification required). Refresh tokens expire every **7 days** unless published.
4. Create **Credentials → OAuth client ID → Desktop app**.
5. In DiskLens: **Add Cloud → Google Drive** → either **Import JSON instead…** or paste `Client ID` and `Client secret`.

To include Shared Drives, open **Edit source** after signing in and toggle **Include Google Shared Drives on refresh**.

## 2. OneDrive (Microsoft Entra)
1. Open [Microsoft Entra → App registrations](https://portal.azure.com/#view/Microsoft_AAD_RegisteredApps/ApplicationsListBlade) → **New registration**.
2. Supported account types: *Accounts in any organizational directory and personal Microsoft accounts* (tenant `common`).
3. Redirect URI: **Public client/native (mobile & desktop)** → `http://127.0.0.1:53682/`.
4. Under **Authentication**, enable **Allow public client flows**.
5. Under **API permissions → Microsoft Graph → Delegated**, add `Files.Read`, `offline_access`, and `User.Read`.
6. In DiskLens: **Add Cloud → OneDrive** → paste your **Application (client) ID** (secret optional for PKCE public apps).

## 3. Dropbox
1. Open [Dropbox App Console](https://www.dropbox.com/developers/apps) → **Create app** → **Scoped access** → **Full Dropbox**.
2. Under **Permissions**, enable:
   - `files.metadata.read`
   - `account_info.read`
3. Under **Settings → Redirect URIs**, add `http://127.0.0.1:53682/`.
4. In DiskLens: **Add Cloud → Dropbox** → paste your **App key** (secret optional for PKCE public apps).

## 4. S3-Compatible (AWS S3, Cloudflare R2, Backblaze B2, Wasabi, MinIO)
No OAuth console required. Create a **read-only** access key with only `s3:ListBucket` permission:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["s3:ListBucket"],
      "Resource": ["arn:aws:s3:::YOUR-BUCKET-NAME"]
    }
  ]
}
```

In DiskLens: **Add Cloud → S3 / R2 / B2 / MinIO** → enter endpoint (blank for AWS S3, e.g. `https://<account>.r2.cloudflarestorage.com` for R2), region (`us-east-1` or `auto`), bucket, optional prefix, and read-only keys. Enable **path-style URLs** for MinIO or custom self-hosted endpoints.

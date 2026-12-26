#!/usr/bin/env bash
# Writes backend/.env, next/.env.local and testing/.env for the E2E and load jobs.
set -euo pipefail

cp backend/.env.example backend/.env
{
  for name in NEXT_PUBLIC_FIREBASE_API_KEY NEXT_PUBLIC_FIREBASE_AUTH_DOMAIN \
    NEXT_PUBLIC_FIREBASE_PROJECT_ID NEXT_PUBLIC_FIREBASE_STORAGE_BUCKET \
    NEXT_PUBLIC_FIREBASE_MESSAGING_SENDER_ID NEXT_PUBLIC_FIREBASE_APP_ID \
    FIREBASE_PROJECT_ID FIREBASE_CLIENT_EMAIL FIREBASE_PRIVATE_KEY \
    SUPABASE_URL SUPABASE_SERVICE_ROLE_KEY; do
    printf '%s=%s\n' "$name" "${!name:-}"
  done
  grep '^HMAC_SECRET=' backend/.env
} > next/.env.local

cp testing/.env.example testing/.env
sed -i '/^TEST_PASSWORD=/d;/^FIREBASE_API_KEY=/d' testing/.env
printf 'TEST_PASSWORD=%s\nFIREBASE_API_KEY=%s\n' "${TEST_PASSWORD:-}" "${NEXT_PUBLIC_FIREBASE_API_KEY:-}" >> testing/.env

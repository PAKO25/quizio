# Quizio backend: behavioural specification

## 0. About this document

This document specifies the Quizio backend precisely enough to re-implement it in any programming language. It describes observable behaviour (HTTP contract, business rules, database effects, real-time behaviour, operational contract), not the structure of the current code.

It was derived from the original Go source (`backend/`). Behaviour marked **[verified]** was additionally confirmed against a running instance of it.

**This is the target behaviour of the new backend.** It equals the original except where a flaw was deliberately fixed. Every such place is marked **[changed Q-n]** or **[changed N-n]**, and section 14 lists the original behaviour next to the new one. The original code is a reference only where nothing is marked as changed.

The database schema is in [schema.sql](schema.sql).

**Conventions**

- **MUST** marks behaviour the frontend, the deployment or the existing tests depend on, or that protects data or security.
- **[Q-n]** marks a quirk that is deliberately kept: reproduce it as described.
- **[changed …]** marks a deliberate difference from the original. Implement the behaviour described here, not the original one.
- SQL snippets are normative for *semantics* (which rows, which order, which clock). The implementation may use any data access technique.

## 1. System context

```
Browser ──HTTPS──> Next.js app (frontend + BFF) ──HTTP(S), signed──> Backend (this spec) ──> PostgreSQL 16
                        │
                        ├── Firebase Auth (login, session cookie, custom claims)
                        ├── Supabase Storage (quiz cover images)
                        └── Google Gemini (question generation)
```

The backend's **only** external dependency is PostgreSQL. It never talks to Firebase, Supabase or Gemini, never sees passwords or tokens, and stores image locations as opaque strings. The only client is the BFF; browsers do not call the backend directly.

Responsibilities of the backend:

1. Verify that every request was signed by the BFF (integrity).
2. Trust the identity headers the BFF sends, and enforce authorization rules on them.
3. Persist users, categories, quizzes, questions, answers, attempts and responses.
4. Enforce the quiz lifecycle (draft, scheduled, published, archived).
5. Enforce one timed attempt per user per quiz, with server-side timing.
6. Compute scores and leaderboards.
7. Push live leaderboard updates over Server-Sent Events (SSE), driven by database notifications.

The service keeps no session state. The only in-memory state is the list of live SSE subscribers and the debounce markers (section 10).

## 2. Operational contract

### 2.1 Configuration (environment variables)

A `.env` file in the working directory is loaded if present. Real environment variables take precedence over it. Values are trimmed; a missing or blank required value stops startup with an error.

| Variable | Required | Meaning |
|---|---|---|
| `SERVER_PORT` | yes | Listen port (all interfaces). `8080` in deployment. |
| `DB_HOST` | yes | PostgreSQL host. |
| `DB_PORT` | yes | PostgreSQL port; must be an integer. |
| `DB_NAME` | yes | Database name. |
| `DB_USER` | yes | Database user. |
| `DB_PASSWORD` | yes | Database password (may contain characters that need URL escaping). |
| `DB_SSLMODE` | yes | PostgreSQL `sslmode` (e.g. `disable`, `require`). |
| `HMAC_SECRET` | yes | Shared secret with the BFF. |
| `ENABLE_SWAGGER` | no | API documentation is enabled unless the value equals `false` (case-insensitive, trimmed). |

### 2.2 Startup

The program connects to the database, then listens. The database must answer a ping within 5 seconds, otherwise the process exits with an error.

The backend has **no migration mode** and MUST NOT create or alter the schema. It expects a database already set up with [schema.sql](schema.sql) (section 6.3). (The original ran its migrations on every container start.)

### 2.3 Transport

- If both `certs/cert.pem` and `certs/key.pem` exist (relative to the working directory), serve **HTTPS** with them; otherwise serve plain **HTTP**.
- The container image generates a self-signed certificate at build time: ECDSA P-256, valid 1 year, subject alternative names `localhost`, `backend`, `127.0.0.1`, `::1`.

### 2.4 Time limits

| Limit | Value | Applies to |
|---|---|---|
| Reading a request | 5 s | all requests |
| Writing a response | 10 s | all requests except the SSE stream, which MUST have no write deadline |
| Idle keep-alive connection | 60 s | |
| Request processing | 8 s | all `/api` requests except the SSE stream (database work is cancelled) |

A request that exceeds the processing limit MUST be answered with the endpoint's usual 500 error. **[changed N-10]**

The request body is limited to 1 MiB (1048576 bytes) **[changed N-7]**, see 4.3. There is no rate limiting and no CORS handling.

### 2.5 Deployment contract (Docker Compose, CI)

- The service is named `backend`, listens on 8080 and is reached by the BFF at `https://backend:8080` (certificate verification disabled on the BFF side).
- The database host in Compose is `postgres` (PostgreSQL 16, database `appdb`). Because the backend no longer migrates, the deployment MUST load [schema.sql](schema.sql) into a new database, for example by mounting it into `/docker-entrypoint-initdb.d/` of the PostgreSQL container (which runs it only when the data volume is empty). A volume created by the original backend already has this schema.
- The container health check runs `wget` **inside the backend container** against `https://localhost:8080/swagger/doc.json`. The new image MUST contain `wget` and keep answering that URL with 200, or the Compose health check must be changed with it. With `ENABLE_SWAGGER=false` this check fails.
- CI (`.github/workflows/ci.yml`) lints, builds and unit-tests `backend/` with Go tooling, and end-to-end jobs run it natively (`go run`, and a built `./cmd/server` on port 18081) after running `migrate`. All of this needs replacing; see [applicable_existing_tests.md](applicable_existing_tests.md).
- `/swagger/...` requests, including the health check, are unauthenticated and unsigned.
- A panic or unhandled exception in one request MUST produce status 500 for that request and leave the server running.

## 3. HTTP conventions

### 3.1 Request processing order

For every request, in this order:

1. **Integrity check** (section 4). Applies to *every* path, including unknown ones, except `/swagger`.
2. **Identity check** (section 5) for every path under `/api`, **before** path and method matching.
3. Routing.
4. Endpoint logic. Each endpoint in section 9 lists its own validation order, which is observable and should be preserved.

### 3.2 Routing

The table was [verified] against the original.

| Case | Response |
|---|---|
| Path outside `/api` and `/swagger`, correctly signed | 404, `text/plain`, body `404 page not found` |
| Unknown path under `/api`, identity headers present | 404, `text/plain`, same body |
| Unknown path under `/api`, identity headers missing | 401 identity error |
| Known path under `/api`, unsupported method (including `HEAD` and `OPTIONS`), identity headers present | 405, empty body, `Allow` header listing the supported methods |
| Same, identity headers missing | 401 identity error |

A path with a trailing slash is an **unknown path** under the rules above; for example `POST /api/users/` is not registration. **[changed Q-2]** (The exception is `/swagger/`, section 12.) The frontend never sends trailing slashes.

No redirects are issued for `/api`. No request ID or other custom response header is added. **Responses are never compressed**, even when `Accept-Encoding` asks for it.

### 3.3 Responses

- JSON bodies use `Content-Type: application/json`, UTF-8, followed by a newline.
- Status 204 has an empty body.
- Do not compress: the BFF forwards the browser's `Accept-Encoding` and returns the backend's headers unchanged after its own HTTP client has already decompressed the body, so a compressed backend response would break the browser.
- Field names are `snake_case` exactly as in section 8. An "optional" field is **omitted** when its value is null. An empty string is a value and is still sent (one exception: `Attempt.user_name` is omitted when empty). Arrays are always present, `[]` when empty, never `null`.
- Timestamps are RFC 3339 in UTC with suffix `Z` and up to 6 fractional digits (trailing zeros dropped), e.g. `2026-12-26T12:13:03.431414Z`.
- Point values are JSON numbers (double precision); whole values are written without a decimal point (`2`, `1.5`).

### 3.4 Error format

```json
{"error": "<machine code>", "message": "<human text>"}
```

The BFF and frontend act on the **status code**, and in one place on the `error` code (`attempt_finished`). The frontend shows the `error` code to the user in several forms. Keep status codes and `error` codes exactly; keep messages as listed.

Catalogue:

| Status | `error` | `message` |
|---|---|---|
| 400 | `bad_request` | `unable to read request body` |
| 400 | `invalid_payload` | `invalid JSON payload` and the specific validation messages in section 9 |
| 400 | `invalid_query` | specific messages in section 9 |
| 400 | `invalid_quiz_id` | `quiz id is required` |
| 400 | `invalid_question_id` | `question id is required` |
| 400 | `invalid_user_id` | `user id is required` |
| 400 | `invalid_user` | `invalid user ID` (role endpoint only) |
| 401 | `unauthorized` | integrity and identity messages (sections 4, 5) |
| 403 | `forbidden` | specific messages in section 9 |
| 404 | `not_found` | `quiz not found`, `question not found`, `attempt not found`, `user not found` |
| 409 | `user_exists` | `user already exists` |
| 409 | `display_name_taken` | `display name already in use` |
| 409 | `quiz_exists` | `quiz title already exists` |
| 409 | `quiz_locked` | `quiz is already published`, `archived quiz is locked` or `quiz already has attempts` |
| 409 | `quiz_unavailable` | `quiz is not available` |
| 409 | `attempt_exists` | `attempt already exists` |
| 409 | `attempt_finished` | `attempt already finished` |
| 409 | `attempt_expired` | `attempt time limit has passed` |
| 409 | `user_owns_quizzes` | `delete owned quizzes first` |
| 409 | `last_admin` | `at least one admin must remain` |
| 413 | `payload_too_large` | `request body is too large` |
| 500 | `server_error` | `missing HMAC secret` |
| 500 | operation-specific, e.g. `create_quiz_failed` | listed per endpoint |

A unique-constraint violation is PostgreSQL SQLSTATE `23505`; it is what produces the `*_exists` / `*_taken` conflicts.

**Client mistakes are not server errors** **[changed Q-19]**:

| Case | Response |
|---|---|
| Over-long string. Limits in Unicode characters: quiz `title` 255, `image_url` 512, `email` 255, `display_name` 45, `profile_picture` 255 | 400 `invalid_payload` `<field> is too long`. Checked after the required/positive checks and before any database lookup, in the order of the body fields. Trailing spaces count. |
| A NUL character in any JSON string | 400 `invalid_payload` `invalid JSON payload` |
| Unknown `category_id` | 400 `invalid_payload` `category does not exist`. Detected when writing, so after "not found" and "locked" checks. |
| The caller's user row no longer exists (create quiz, start attempt, set display name, set preferences) | 404 `not_found` `user not found` |

All other database failures become the endpoint's 500 error.

**Logging** **[changed N-11]**: every 5xx response writes one log line with a request id, method, path without query string, status, error code and the underlying cause. Bodies, emails, signatures, secrets and query parameter values MUST NOT be logged. The response itself carries no request id.

### 3.5 JSON request bodies

Applies to every endpoint with a body. Any violation gives 400 `invalid_payload` / `invalid JSON payload` [verified].

- The body must be one JSON value. An empty body, or anything other than whitespace after the value, is rejected.
- **Unknown fields are rejected**, at every nesting level.
- Wrong JSON types are rejected (e.g. `"1"` or `1.5` where an integer is required, or an integer outside 32-bit range).
- A missing field, or `null`, gives the field its default: `""`, `0`, `false`, empty list, or "absent" for optional fields. A body of literal `null` is accepted and yields all defaults.
- Field names match **exactly**; a name in the wrong case (`EMAIL`) is an unknown field. **[changed Q-3]** With duplicate keys the last one wins.
- `Content-Type` is not checked.

### 3.6 Path and query parameters

- **ID in the path**: a base-10 integer, 1 to 2147483647 (a leading `+` is accepted). Otherwise 400 with the endpoint's invalid-id code.
- **Integer query parameter**: absent or empty gives the default; unparsable or outside 32-bit range is 400 `invalid_query`.
- **Boolean query parameter**: accepts `1 t T TRUE true True 0 f F FALSE false False`; absent or empty gives `false`; anything else is 400.
- **limit**: after parsing, a value ≤ 0 becomes 20 and a value > 100 becomes 100. The response echoes the normalised value.
- If a parameter is repeated, the **first** value wins.
- Unknown query parameters are ignored.

## 4. Request integrity (HMAC)

### 4.1 Headers

| Header | Content |
|---|---|
| `X-Timestamp` | Unix time in **milliseconds**, decimal |
| `X-Signature` | lowercase hex HMAC-SHA256 (uppercase hex is also accepted) |

### 4.2 Signature

```
signature = hex( HMAC-SHA256( key = trimmed HMAC_SECRET,
                 message = requestTarget
                         ‖ timestamp
                         ‖ value of X-User-Id       (empty if absent)
                         ‖ value of X-User-Email    (empty if absent)
                         ‖ value of X-User-IsAdmin  (empty if absent)
                         ‖ raw body bytes ) )
```

- `‖` is plain byte concatenation with **no separators** [Q-4].
- `requestTarget` is the path plus query string exactly as sent (`/api/quizzes?scope=published&limit=50`).
- `timestamp` is the `X-Timestamp` value, trimmed.
- The HTTP method is **not** signed [Q-5].

Test vectors, secret `test-secret`:

1. `PATCH /api/quizzes/7/attempts`, timestamp `1767225600000`, user id `42`, email `user@example.com`, isAdmin `false`, body `{"updates":[{"question_id":1,"answer_id":2}]}`
   → `56a92e39738c0f3045785d98127489320f10c602003fa72a0ccf714f80ece02c`
2. `GET /api/users/me/submissions?limit=5&offset=0`, same timestamp and identity, empty body
   → `51aa0949bd3e43738dc6cafded674ea39c35ef68739005d998dc4a6cf4399f01`

### 4.3 Verification order and failures

| # | Check | Failure |
|---|---|---|
| 0 | Exempt: path is `/swagger` or starts with `/swagger/` | (skip all checks) |
| 1 | Server has a non-blank secret | 500 `server_error` `missing HMAC secret` |
| 2 | `X-Timestamp` present and non-blank | 401 `missing X-Timestamp header` |
| 3 | `X-Signature` present and non-blank | 401 `missing X-Signature header` |
| 4 | Timestamp is an integer | 401 `invalid X-Timestamp header` |
| 5 | \|server now − timestamp\| ≤ 10000 ms (both directions) | 401 `stale X-Timestamp header` |
| 6 | Body is at most 1 MiB, enforced while reading **[changed N-7]** | 413 `payload_too_large` |
| 7 | Body can be read | 400 `bad_request` |
| 8 | Signature is valid hex and matches (constant-time comparison) | 401 `invalid X-Signature header` |

The body must remain readable by the endpoint afterwards. A request may be replayed within the time window; there is no nonce.

**No address-based exemption** **[changed Q-1]**: the client's address, real or claimed, plays no part. `True-Client-IP`, `X-Real-IP` and `X-Forwarded-For` are never read. Requests from loopback must be signed like any other. (The original skipped all checks for `127.0.0.1` and believed those headers, so anyone could bypass the signature.) Unsigned local `curl` and Swagger's "Try it out" therefore do not work against `/api`.

## 5. Identity and authorization

### 5.1 Identity headers

The BFF authenticates the user with Firebase and sends:

| Header | Content |
|---|---|
| `X-User-Id` | backend user id |
| `X-User-Email` | user email |
| `X-User-IsAdmin` | `true` or `false` |

Required on all `/api` requests except exactly `POST /api/users` and `GET /api/users/lookup`. Checks, in order (all 401 `unauthorized`):

1. `X-User-Email` empty → `missing X-User-Email header`
2. `X-User-Id` empty → `missing X-User-Id header`
3. `X-User-Id` not a 32-bit integer → `invalid X-User-Id header` (zero and negative values pass)

The user is an admin iff `X-User-IsAdmin` is exactly `true` or `1`.

The backend trusts these values completely: it does **not** look up the user, compare the email with the id, or read `is_admin` from the database. Their authenticity rests on the HMAC signature.

Known limitation (kept): admin rights come from the BFF session, so a revoked admin may keep them until that session expires. The backend MUST NOT "correct" this from the database; existing tests depend on the header deciding.

### 5.2 Authorization matrix

| Operation | Who |
|---|---|
| Register user | a validly signed request **without** `X-User-Id` (the BFF's own registration call) **[changed N-1]** |
| Look up user by email | anyone with a valid signature |
| Own profile, preferences, display name, deletion, open sessions, submissions | the identified user (always `X-User-Id`) |
| Change a role | admin, with the self-revocation and last-admin rules (9.1) |
| List categories; list published quizzes; quiz info | any identified user |
| List unpublished or archived quizzes | admin |
| Create, read full (with correct answers), update, publish, archive, delete quizzes | admin |
| Create, update, delete questions | admin |
| Start, read, answer, finish an attempt | the identified user, own attempt only |
| List all attempts of a quiz; read another user's attempt | admin |
| Live leaderboard stream | any identified user; emails are redacted (10.1) **[changed Q-6]** |
| Leaderboard as one JSON response | admin **[changed Q-18]** |

Quiz ownership is recorded but **never used for authorization**: any admin may change any quiz.

The BFF also blocks non-admins on admin routes; the backend MUST enforce the rules itself regardless.

## 6. Data model

PostgreSQL 16, schema `quizio`, created by [schema.sql](schema.sql). Table names are case-sensitive (quoted); column names are written here as declared and are case-insensitive. The existing tests read and write these tables directly, so **the physical schema, including names, is part of the contract**.

### 6.1 Tables

**`quizio."User"`**

| Column | Type | Constraints |
|---|---|---|
| `id_User` | int, identity (always generated) | primary key |
| `email` | varchar(255) | not null, unique |
| `is_admin` | boolean | not null, default false |
| `displayName` | varchar(45) | null, unique |
| `language` | int | not null, default 0 |
| `theme` | int | not null, default 0 |
| `profile_picture` | varchar(255) | null |

**`quizio."Category"`**

| Column | Type | Constraints |
|---|---|---|
| `id_Category` | int identity | primary key |
| `name` | varchar(255) | not null, unique |

Seeded, in this order: `General`, `Science`, `History`, `Geography`, `Pop Culture`, `Sports`. There is no API to change categories.

**`quizio."Quiz"`**

| Column | Type | Constraints |
|---|---|---|
| `id_Quiz` | int identity | primary key |
| `title` | varchar(255) | not null, unique (case-sensitive) |
| `time_limit` | interval | not null |
| `description` | text | null |
| `created_at` | timestamp (no zone) | not null, default now |
| `publish_date` | timestamp (no zone) | null |
| `tk_User` | int | not null → `User` on delete **cascade** |
| `is_archived` | boolean | not null, default false |
| `tk_Category` | int | null → `Category` on delete **set null** |
| `image_url` | varchar(512) | null |

**`quizio."Question"`**: `id_Question` int identity PK; `title` text not null; `value` double precision not null; `tk_Quiz` int not null → `Quiz` cascade.

**`quizio."Answer"`**: `id_Answer` int identity PK; `title` text not null; `tk_Question` int not null → `Question` cascade; `is_correct` boolean not null.

**`quizio."Attempt"`**

| Column | Type | Constraints |
|---|---|---|
| `id_Attempt` | int identity | primary key |
| `start_time` | timestamp (no zone) | not null |
| `time_taken` | time | null while in progress |
| `tk_Quiz` | int | not null → `Quiz` cascade |
| `tk_User` | int | not null → `User` cascade |

Unique `(tk_User, tk_Quiz)`: **one attempt per user per quiz**.

**`quizio."Attempt_Question"`** (the chosen answers): `tk_Attempt` → `Attempt` cascade; `tk_Question` → `Question` cascade; `tk_Answer` → `Answer` cascade; primary key `(tk_Attempt, tk_Question)`, so one answer per question per attempt.

All foreign-key columns are indexed.

### 6.2 Trigger

After insert or update of a row in `Attempt`: if `time_taken` goes from null to non-null (or a row is inserted with it non-null), send `NOTIFY leaderboard_update, '<tk_Quiz>'`. The notification is part of the database, so it also fires for changes made by other processes (tests use this).

```sql
CREATE OR REPLACE FUNCTION quizio.notify_leaderboard_update() RETURNS TRIGGER AS $$
BEGIN
  IF (TG_OP = 'INSERT' AND NEW.time_taken IS NOT NULL) OR
     (TG_OP = 'UPDATE' AND OLD.time_taken IS NULL AND NEW.time_taken IS NOT NULL) THEN
    PERFORM pg_notify('leaderboard_update', NEW.tk_Quiz::text);
  END IF;
  RETURN NEW;
END; $$ LANGUAGE plpgsql;

CREATE TRIGGER attempt_leaderboard_update_trigger
AFTER INSERT OR UPDATE ON quizio."Attempt"
FOR EACH ROW EXECUTE FUNCTION quizio.notify_leaderboard_update();
```

### 6.3 Schema setup (no migrations)

[schema.sql](schema.sql) is the authoritative definition: the final state of the original four migrations as one script, verified to produce an identical catalogue. The new backend has no migration mechanism.

- A new, empty database is set up by applying the script once (2.5).
- A database migrated by the original backend (version 4) already has this schema and needs nothing. None of the fixes in this document changes the schema.
- The script also creates `public.schema_migrations` with the single row (4, false). The backend MUST NOT use it. It exists because an existing test script checks it, and it lets the original backend run against the same database.
- The schema MUST NOT be changed without revisiting this section: an existing test script refuses any database whose recorded version is not 4.

## 7. Domain rules

### 7.1 Time

All `timestamp` columns hold **UTC wall-clock time without a zone**. The database session time zone MUST be UTC (the default of the deployed PostgreSQL), and the application MUST read and write these columns as UTC. Comparisons mix the database clock and the application clock; both are assumed synchronised.

| Decision | Clock |
|---|---|
| Value of `created_at`, `start_time` | database |
| Which quizzes a list shows as published | database |
| Whether quiz info is visible / an attempt may start / publishing is locked | application |
| Whether an attempt is expired, and finalization | database |
| Expiry check when saving answers | application **or** database (either one expires it), read after the row lock is held (9.5) |
| HMAC timestamp window | application |

### 7.2 Quiz lifecycle

State derives from `is_archived` and `publish_date`:

| State | Condition |
|---|---|
| Draft | not archived, `publish_date` null |
| Scheduled | not archived, `publish_date` in the future |
| Published | not archived, `publish_date` ≤ now |
| Archived | archived (whatever `publish_date` is) |

| Operation | Draft | Scheduled | Published | Archived |
|---|---|---|---|---|
| Edit quiz metadata, edit questions (while it has no attempts) | allowed | **locked** | **locked** | **locked** |
| Publish / schedule | allowed | allowed (reschedule or publish now) | 409 | 409 |
| Unpublish (clear `publish_date`) | allowed (no-op) | allowed | **allowed** | 409 |
| Archive / unarchive | allowed | allowed | allowed | allowed |
| Delete | allowed | allowed | allowed | allowed |
| Visible in info, attempt can start | no | no | yes | no |

- "Locked" for editing means: archived **or** `publish_date` is set at all.
- Archiving keeps `publish_date`; unarchiving restores the earlier state.
- **A quiz that has at least one attempt cannot be edited**, whatever its state: update quiz and create, update or delete question give 409 `quiz_locked` `quiz already has attempts`, checked directly after the locked check. **[changed Q-7]** Unpublish, republish, archive and delete stay allowed. (The original allowed editing after unpublishing, which deleted stored responses and altered past scores.)
- Nothing requires a quiz to have questions, or a question to have a correct answer, in order to publish. More than one answer may be marked correct.
- Scheduled quizzes become visible by time alone; there is no background job.

### 7.3 Attempt lifecycle

```
(none) ──start──> In progress ──finish──────────────> Finished (time_taken = min(now − start, limit, 23:59:59))
                      └──── time limit passed ─────> Finished (time_taken = min(limit, 23:59:59)), applied lazily
```

- Finished means `time_taken` is not null. It is irreversible; there is no retry.
- **Lazy finalization**: there is no timer. An expired attempt stays unfinished in the database until a request reads or touches it (table below). Every read that shows attempts or results finalizes first, so users never see an expired attempt as unfinished or missing. **[changed Q-8]**

| Request | Finalizes |
|---|---|
| Get own attempt | that attempt, if expired |
| Save answers | that attempt, if expired (then rejects the save) |
| Finish | that attempt, expired or not |
| Admin: read a user's attempt | that attempt, if expired |
| Get open sessions, get submissions | all of the user's expired attempts |
| SSE initial snapshot, leaderboard JSON, admin attempt list | all expired attempts **of that quiz** **[changed Q-8]** |
| Quiz list | nothing is written; `is_completed` counts an expired attempt as completed **[changed Q-8]** |
| Recomputing the leaderboard after a notification | nothing |

Finalization statements (only ever touch rows where `time_taken IS NULL`):

```sql
-- expired only:  WHERE ... AND now() >= start_time + time_limit
SET time_taken = time '00:00' + LEAST(quiz.time_limit, interval '86399 seconds')
-- explicit finish:
SET time_taken = time '00:00' + LEAST(now() - start_time, quiz.time_limit, interval '86399 seconds')
```

`time_taken` is reported as whole seconds (fraction truncated). It is a time-of-day value and would wrap at 24 hours, so time limits are restricted to less than 24 hours on create and update, and the stored value is capped at 23:59:59 for quizzes that already have a longer limit. **[changed Q-9]**

When finalization changes no row (another request finalized first), **re-read the attempt** and use that. A response that reveals correctness therefore always contains `time_taken_seconds`. **[changed N-3]**

- An attempt remains usable (read, answer, finish) if its quiz is unpublished or archived after the start. Only *starting* checks availability.

### 7.4 Visibility of correct answers

`is_correct` is always present on every answer object. When correctness is hidden it is sent as `false` for **all** answers; it is not omitted. Correctness MUST be hidden while the user's own attempt is in progress (start, save answers, read active attempt). It is revealed once the attempt is finished, and to admins in full-quiz, create and question responses and in the admin attempt view (even for an attempt still in progress).

### 7.5 Scoring

For a quiz definition and an attempt's responses:

- `max_points` = sum of `value` over all questions of the quiz.
- `achieved_points` = sum of `value` of each question whose chosen answer is marked correct and belongs to that question.

There is no partial credit and no time bonus. This is the **only** scoring rule and is used everywhere, including the admin attempt list **[changed N-2]**. Scores are **never stored**; they are computed from the current quiz definition on every request. Question values may be zero or negative (not validated).

### 7.6 Display names

- "User name" (in attempts): `displayName`, or if null or empty, the part of the email before the first `@`. (In the admin attempt list, if that is also empty, the whole email.)
- Leaderboard `display_name`: `displayName`, omitted if null or empty. In the SSE stream also omitted if it contains `@` (10.1).

## 8. Response objects

`?` marks an optional field (omitted when null).

**User**: `id` int, `email` string, `is_admin` bool, `display_name?` string, `language` int, `theme` int, `profile_picture?` string.

**Quiz**: `id`, `title`, `description?`, `created_at` timestamp, `publish_date?` timestamp, `owner_id`, `is_archived` bool, `time_limit_seconds` int, `question_count?` int, `category_id?` int, `image_url?` string, `category_name?` string, `is_completed` bool (always present).

Which optional or computed Quiz fields each response carries:

| Response of | `question_count` | `category_name` | `is_completed` |
|---|---|---|---|
| List quizzes | yes | yes | real value |
| Full quiz, quiz info, all attempt responses | yes | yes | always `false` |
| Create quiz | yes | **no** | always `false` |
| Update, publish, unpublish, archive | **no** | **no** | always `false` |

**Answer**: `id`, `title`, `is_correct`.

**Question**: `id`, `title`, `value` number, `quiz_id`, `answers` [Answer]. Questions are ordered by id ascending, answers by id ascending.

**Attempt**: `id`, `start_time`, `time_taken_seconds?` (present iff finished), `quiz_id`, `user_id`, `user_name?` (present only where section 9 says so).

**Response** (chosen answer): `question_id`, `answer_id`. Order is not defined.

**AttemptResult**: `{ "attempt": Attempt, "quiz": Quiz, "questions": [Question], "responses": [Response] }`.

Example:

```json
{"attempt":{"id":2,"start_time":"2026-12-26T12:13:03.740083Z","time_taken_seconds":14,"quiz_id":1,"user_id":2,"user_name":"user"},
 "quiz":{"id":1,"title":"Q1","created_at":"2026-12-26T12:13:03.431414Z","publish_date":"2026-12-26T12:13:03.731309Z","owner_id":1,"is_archived":false,"time_limit_seconds":600,"question_count":1,"is_completed":false},
 "questions":[{"id":1,"title":"a","value":1.5,"quiz_id":1,"answers":[{"id":1,"title":"y","is_correct":true},{"id":2,"title":"n","is_correct":false}]}],
 "responses":[{"question_id":1,"answer_id":1}]}
```

## 9. Endpoints

Overview:

| Method and path | Purpose | Admin |
|---|---|---|
| `POST /api/users` | register | no identity needed |
| `GET /api/users/lookup` | find user by email | no identity needed |
| `GET /api/users/me` | own profile | |
| `PATCH /api/users/me/display-name` | set display name | |
| `PATCH /api/users/me/preferences` | set language and theme | |
| `PATCH /api/users/{userId}/role` | grant or revoke admin | yes |
| `DELETE /api/users/me` | delete own account | |
| `GET /api/users/me/open-sessions` | attempts in progress | |
| `GET /api/users/me/submissions` | finished attempts with scores | |
| `GET /api/categories` | list categories | |
| `GET /api/quizzes` | list quizzes | partly |
| `POST /api/quizzes` | create quiz with questions | yes |
| `GET /api/quizzes/{quizId}` | full quiz with correct answers | yes |
| `GET /api/quizzes/{quizId}/info` | public quiz summary | |
| `PUT /api/quizzes/{quizId}` | update metadata | yes |
| `PATCH /api/quizzes/{quizId}/publish` | publish, schedule, unpublish | yes |
| `PATCH /api/quizzes/{quizId}/archive` | archive, unarchive | yes |
| `DELETE /api/quizzes/{quizId}` | delete quiz | yes |
| `POST /api/quizzes/{quizId}/questions` | add question | yes |
| `PUT /api/questions/{questionId}` | update question | yes |
| `DELETE /api/questions/{questionId}` | delete question | yes |
| `POST /api/quizzes/{quizId}/attempts` | start attempt | |
| `GET /api/quizzes/{quizId}/attempts` | own attempt | |
| `PATCH /api/quizzes/{quizId}/attempts` | save answers | |
| `POST /api/quizzes/{quizId}/attempts/finish` | finish | |
| `GET /api/quizzes/{quizId}/attempts/admin` | all attempts of a quiz | yes |
| `GET /api/quizzes/{quizId}/attempt/{userId}` | one user's attempt (singular `attempt`) | yes |
| `GET /api/quizzes/{quizId}/leaderboard/stream` | live leaderboard (SSE) | |
| `GET /api/quizzes/{quizId}/leaderboard` | leaderboard as JSON (10.5) | yes |
| `GET /swagger/*` | API documentation | unsigned |

In the numbered steps below, "admin check" means: not admin → 403 `forbidden` with the given message.

### 9.1 Users

#### POST /api/users — register

Body: `email` (string), `display_name?`, `language` (int), `theme` (int), `profile_picture?`.

0. `X-User-Id` header present and non-empty → 403 `forbidden` `registration is not available to signed-in users`, before the body is read. **[changed N-1]**
1. Decode body.
2. `email` empty → 400 `invalid_payload` `email is required`; then the length checks (3.4).
3. Insert with `is_admin = false` (cannot be set by the client).
   - unique violation (email **or** display name) → 409 `user_exists`
   - other failure → 500 `create_user_failed` `failed to create user`

**201** `{"user": User}`.

No format validation or normalisation of the email (the BFF trims and lowercases it). `display_name: ""` is stored as an empty string, which then counts for uniqueness [Q-10].

#### GET /api/users/lookup — find by email

The email comes from the **`X-User-Email` header** (trimmed), not from the URL.

1. Empty → 400 `invalid_payload` `email is required`.
2. Exact, case-sensitive match. None → 404 `user not found`; failure → 500 `get_user_failed` `failed to load user`.

**200** `{"user": User}`.

The BFF uses it at login (404 → register) and when granting admin rights by email.

#### GET /api/users/me

Load the user with id `X-User-Id`. None → 404 `user not found`; failure → 500 `get_user_failed`. **200** `{"user": User}`.

#### PATCH /api/users/me/display-name

Body: `display_name`.

1. Decode.
2. Empty → 400 `invalid_payload` `display_name is required` (whitespace only is accepted; no trimming).
3. More than 45 characters → 400 `display_name is too long`.
4. Update. Unique violation → 409 `display_name_taken`; non-existent user → 404 `user not found`; any other failure → 500 `update_user_failed` `failed to update user`.

**200** `{"user": User}`.

#### PATCH /api/users/me/preferences

Body: `language`, `theme` (ints, no range check). **Both are always overwritten**; an omitted one becomes 0. Non-existent user → 404 `user not found`; failure → 500 `update_preferences_failed` `failed to update preferences`. **200** `{"user": User}`.

The frontend uses small integer codes; the backend does not interpret them.

#### PATCH /api/users/{userId}/role

Body: `is_admin` (bool).

1. `userId` not a positive 32-bit integer → 400 `invalid_user` `invalid user ID`.
2. Decode.
3. Admin check: `admin access required`.
4. `is_admin` false and target ≠ caller → 403 `forbidden` `admins can only revoke their own admin access`.
5. Unknown user → 404 `user not found`.
6. When revoking: if no **other** user has `is_admin = true` → 409 `last_admin` `at least one admin must remain`. **[changed N-9]** The check and the update MUST be in one transaction that serializes concurrent revocations (for example by locking the admin rows).
7. Update. Failure → 500 `update_role_failed` `failed to update role`.

**200** `{"user": User}`.

The first admin has to be set directly in the database. (On a 409 the BFF changes nothing in Firebase and reports the error code.)

#### DELETE /api/users/me

1. If the caller owns any quiz → 409 `user_owns_quizzes` `delete owned quizzes first`. **[changed Q-11]** (The original cascaded to the quizzes and to other users' attempts on them.)
2. Delete the user row. **204** also when no such user exists. Failure → 500 `delete_user_failed` `failed to delete user`.

Cascade: the user's attempts and responses.

#### GET /api/users/me/open-sessions

1. Finalize all expired attempts of the user (failure → 500 `finalize_attempts_failed` `failed to finalize expired attempts`).
2. List the user's unfinished, unexpired attempts, newest `start_time` first, then attempt id descending **[changed N-6]** (failure → 500 `list_open_sessions_failed` `failed to list open sessions`).

**200**

```json
{"attempts":[{"attempt":{"id":5,"start_time":"…","quiz_id":9,"user_id":2},"time_limit_seconds":600}]}
```

The inner object has exactly those four fields.

#### GET /api/users/me/submissions

Query: `limit` (default 20), `offset` (default 0).

1. Parse `limit` (400 `invalid_query` `invalid limit`), then `offset` (400 `invalid_query` `invalid offset`); normalise `limit`.
2. `offset` < 0 → 400 `invalid_payload` `offset must be non-negative` (note the code).
3. Finalize all expired attempts of the user (500 `finalize_attempts_failed`).
4. List finished attempts, newest `start_time` first, then attempt id descending **[changed N-6]**, with limit and offset (500 `list_submissions_failed` `failed to list submissions`).
5. For each: load quiz title, questions and responses, and score (500 `get_quiz_failed`, `load_questions_failed`, `list_responses_failed`).

**200**

```json
{"results":[{"quiz_id":1,"quiz_title":"Q1","start_time":"…","time_taken_seconds":14,"max_points":3.5,"achieved_points":1.5}],"limit":20,"offset":0}
```

Includes attempts on quizzes since archived or unpublished. There is no total count.

### 9.2 Categories

#### GET /api/categories

All categories ordered by `name` ascending (database collation). **200** `{"categories":[{"id":1,"name":"General"}, …]}`. Failure → 500 `list_categories_failed` `failed to fetch categories`.

### 9.3 Quizzes

#### GET /api/quizzes — list

| Query | Default | Meaning |
|---|---|---|
| `scope` | `published` | `published`, `not_published`, `archived` |
| `title` | empty | case-insensitive substring of the title |
| `owner_id` | 0 | 0 = any owner |
| `submitted_only` | false | only quizzes on which the caller has an attempt |
| `sort` | empty | `category` |
| `limit` | 20 | max 100 |
| `offset` | 0 | |

Validation order:

1. `scope` not one of the three → 400 `invalid_query` `scope must be one of: published, not_published, archived`.
2. Non-admin and scope ≠ `published` → 403 `forbidden` `only admins can list unpublished or archived quizzes`.
3. `owner_id` unparsable → 400 `invalid owner_id`; negative → 400 `owner_id must be non-negative`.
4. `submitted_only` unparsable → 400 `invalid submitted_only`.
5. `limit` unparsable → 400 `invalid limit`; `offset` unparsable → 400 `invalid offset`.
6. `offset` < 0 → 400 `offset must be non-negative`.

(All with `error` = `invalid_query`.) Query failure → 500 `list_quizzes_failed` `failed to list quizzes`.

Filtering:

- `published`: not archived, `publish_date` set and ≤ database now.
- `not_published`: **every non-archived quiz**, including published ones [Q-12]. The admin UI relies on this.
- `archived`: archived.
- `title`: PostgreSQL `ILIKE '%' || title || '%'`, so `%`, `_` and `\` in the input act as pattern characters.
- `submitted_only`: an attempt of the caller exists, **finished or not**.
- Filters combine with AND.

Ordering:

| `sort` | scope | order |
|---|---|---|
| `category` | any | category name ascending (quizzes without category **last**), then quiz id ascending |
| empty | `published` | `publish_date` descending, then id descending **[changed N-6]** |
| empty | other | `created_at` descending, then id descending **[changed N-6]** |
| any other value | any | unspecified |

`is_completed` = the caller has an attempt that is finished **or whose time limit has passed** (computed, not written). **[changed Q-8]** `submitted_only` is unaffected: it counts any attempt.

**200** `{"quizzes":[Quiz],"limit":20,"offset":0}`. There is no total count.

#### POST /api/quizzes — create

Body:

```json
{"owner_id": 0, "title": "…", "description": "…", "time_limit_seconds": 600,
 "category_id": 1, "image_url": "…",
 "questions": [{"title": "…", "value": 1.0, "answers": [{"title": "…", "is_correct": true}]}]}
```

`owner_id` is accepted and **ignored**: the owner is the caller.

1. Admin check: `only admins can create quizzes`.
2. Decode.
3. `title` empty → `title is required`.
4. `time_limit_seconds` ≤ 0 → `time_limit_seconds must be positive`; > 86399 → `time_limit_seconds must be less than 24 hours` **[changed Q-9]**.
5. `questions` empty → `questions are required`; then the length checks (3.4).
6. **In one transaction** (500 `tx_failed` `failed to start transaction`):
   1. Insert the quiz. Duplicate title → 409 `quiz_exists`; unknown `category_id` → 400 `category does not exist`; unknown caller id → 404 `user not found`; other failure → 500 `create_quiz_failed` `failed to create quiz`.
   2. For each question in order: `title` empty → `question title is required`; no answers → `question answers are required`; insert (500 `create_question_failed` `failed to create question`).
   3. For each of its answers in order: `title` empty → `answer title is required`; insert (500 `create_answer_failed` `failed to create answer`).
7. Commit (500 `commit_failed` `failed to commit quiz`).

(Messages in steps 3 to 6 without an error code are 400 `invalid_payload`.) Any failure rolls back everything.

**201** `{"quiz": Quiz, "questions": [Question]}` with correct flags.

#### GET /api/quizzes/{quizId} — full quiz

1. ID.
2. Admin check: `only admins can view the full quiz details`. (Before the lookup, so non-admins cannot probe which ids exist. **[changed Q-13]**)
3. Load quiz; none → 404 `quiz not found` (500 `get_quiz_failed` `failed to load quiz`).
4. Load questions (500 `load_questions_failed` `failed to load quiz questions`).

**200** `{"quiz": Quiz, "questions": [Question]}` with correct flags.

#### GET /api/quizzes/{quizId}/info

1. ID. 2. Load quiz (404 / 500 as above). 3. Unless **published** → 404 `quiz not found`.

**200** `{"quiz": Quiz}`. No admin exception: admins also get 404 for drafts here.

#### PUT /api/quizzes/{quizId} — update metadata

Body: `title`, `description?`, `time_limit_seconds`, `category_id?`, `image_url?`.

1. ID. 2. Admin check: `only admins can update quizzes`. 3. Decode. 4. `title` empty → `title is required`. 5. `time_limit_seconds` ≤ 0 → `time_limit_seconds must be positive`; > 86399 → `time_limit_seconds must be less than 24 hours` **[changed Q-9]**; then the length checks (3.4). 6. Unknown quiz → 404 (500 `get_quiz_failed`). 7. Archived or `publish_date` set → 409 `quiz_locked` `quiz is already published`. 8. Has attempts → 409 `quiz_locked` `quiz already has attempts` **[changed Q-7]**. 9. Update; duplicate title → 409 `quiz_exists`; unknown category → 400 `category does not exist`; other failure → 500 `update_quiz_failed` `failed to update quiz`.

This is a **full replacement**: an omitted `description`, `category_id` or `image_url` becomes null. **200** `{"quiz": Quiz}`.

#### PATCH /api/quizzes/{quizId}/publish

Body: `publish_date?` (RFC 3339 with `Z` or an offset), `unpublish?` (bool). A value without time or zone is an invalid payload.

1. ID. 2. Admin check: `only admins can publish quizzes`. 3. Decode. 4. Unknown quiz → 404 (500 `get_quiz_failed`). 5. Archived → 409 `quiz_locked` `archived quiz is locked`.
6. If `unpublish` is true: set `publish_date` to null (500 `unpublish_quiz_failed` `failed to unpublish quiz`) and return. `publish_date` is ignored.
7. If `publish_date` is already ≤ now → 409 `quiz_locked` `quiz is already published`.
8. Set `publish_date` to the given value, or now if absent. Past values are accepted (publishes immediately). Failure → 500 `publish_quiz_failed` `failed to publish quiz`.

**200** `{"quiz": Quiz}`.

**Time zones** **[changed Q-14]**: convert the supplied instant to UTC before storing it (`12:00+05:00` is stored as `07:00`). "Now" is the current UTC time. Neither may depend on the server's local time zone. (The original stored the wall-clock digits and dropped the offset.)

#### PATCH /api/quizzes/{quizId}/archive

Body: `is_archived` (bool; omitted = `false`, i.e. unarchive).

1. ID. 2. Admin check: `only admins can archive quizzes`. 3. Decode. 4. Set the flag. Unknown quiz → 404 `quiz not found` **[changed Q-15]**; failure → 500 `archive_quiz_failed` `failed to archive quiz`.

**200** `{"quiz": Quiz}`.

#### DELETE /api/quizzes/{quizId}

1. ID. 2. Admin check: `only admins can delete quizzes`. 3. Delete (cascades to questions, answers, attempts, responses).

**204**, also when the quiz does not exist [Q-15]. Failure → 500 `delete_quiz_failed` `failed to delete quiz`. Allowed in every state.

### 9.4 Questions

#### POST /api/quizzes/{quizId}/questions

Body: `title`, `value`, `answers` [{`title`, `is_correct`}].

1. ID. 2. Admin check: `only admins can manage questions`. 3. Decode. 4. Unknown quiz → 404 (500 `get_quiz_failed`). 5. Archived or `publish_date` set → 409 `quiz_locked` `quiz is already published`; has attempts → 409 `quiz_locked` `quiz already has attempts` **[changed Q-7]**. 6. `title` empty → `title is required`. 7. No answers → `answers are required`. 8. Transaction (500 `tx_failed` if it cannot start): insert question (500 `create_question_failed`), then each answer (empty title → 400 `answer title is required`; 500 `create_answer_failed`); commit (500 `commit_failed` `failed to commit question`).

**201** Question (bare object, not wrapped). `value` omitted → 0.

#### PUT /api/questions/{questionId}

Body as above; `answers` optional.

1. ID (400 `invalid_question_id`). 2. Admin check. 3. Decode. 4. Unknown question → 404 `question not found` (500 `get_question_failed` `failed to load question`). 5. Quiz state (500 `get_quiz_failed`), locked → 409, has attempts → 409 `quiz already has attempts` **[changed Q-7]**. 6. `title` empty → `title is required`. 7. Transaction (500 `tx_failed`): update `title` and `value` (500 `update_question_failed` `failed to update question`); then
   - `answers` non-empty: delete all existing answers (500 `delete_answers_failed` `failed to update answers`) and insert the new ones (same errors as create). **Answer ids change.**
   - `answers` empty or omitted: keep them (500 `load_answers_failed` `failed to load answers`).
8. Commit.

`value` is always overwritten (omitted → 0). **200** Question with the resulting answers.

#### DELETE /api/questions/{questionId}

1. ID. 2. Admin check. 3. Unknown question → 404 (500 `get_question_failed`). 4. Quiz locked → 409 (500 `get_quiz_failed`), has attempts → 409 `quiz already has attempts` **[changed Q-7]**. 5. Delete (500 `delete_question_failed` `failed to delete question`). **204**.

Deleting the last question is allowed.

**How the admin UI edits a quiz** (worth knowing for compatibility): `PUT` the metadata, `POST` every question anew, then `DELETE` every old question; on failure it deletes the newly created ones.

### 9.5 Attempts

#### POST /api/quizzes/{quizId}/attempts — start

No body is read.

1. ID. 2. Load quiz; none → 404 `quiz not found` (500 `get_quiz_failed`). 3. Not **published** → 409 `quiz_unavailable`. 4. Insert attempt with `start_time = now()`. Already exists (finished or not) → 409 `attempt_exists`; caller id not a user → 404 `user not found`; other failure → 500 `create_attempt_failed` `failed to create attempt`. 5. Build the result (500 `build_results_failed` `failed to build attempt result`).

**201** AttemptResult; correctness **hidden**; `responses` empty; no `user_name`.

The unique constraint, not a prior read, MUST enforce "one attempt" so that concurrent starts give exactly one 201.

#### GET /api/quizzes/{quizId}/attempts — own attempt

1. ID. 2. Load the caller's attempt; none → 404 `attempt not found` (also when the quiz does not exist); failure → 500 `get_attempt_failed` `failed to load attempt`.
3. - **Finished**: result with correctness **revealed**.
   - **Unfinished but expired**: finalize (500 `finalize_attempt_failed` `failed to finalize attempt`), result **revealed**. The `attempt` object in this one response has `time_taken_seconds` and **no `user_name`**. If another request finalized it in between, re-read it (7.3) **[changed N-3]**.
   - **Active**: result with correctness **hidden**.

**200** AttemptResult, `user_name` present except as noted.

The frontend calls this when opening the attempt page and starts an attempt on 404; on a 409 from the start it calls this again.

#### PATCH /api/quizzes/{quizId}/attempts — save answers

Body: `{"updates":[{"question_id":1,"answer_id":3}]}`.

Steps 3 to 6 run **in one transaction** **[changed Q-16]**, so that answers cannot be saved after the attempt has been finished and its correct answers revealed. (A failure to begin or commit is 500 `update_attempt_failed`.)

1. ID.
2. Decode.
3. Load the caller's attempt **and lock its row** (404 `attempt not found`; 500 `get_attempt_failed`).
4. Finished → 409 `attempt_finished`.
5. Expired (database clock ≥ start + limit, or application now > start + limit, both read **after** the lock was obtained; in PostgreSQL `clock_timestamp()`, not `now()`) → set `time_taken` to the limit (capped as in 7.3), **commit**, → 409 `attempt_expired` (also if that write fails).
6. For each update **in order**:
   1. `question_id` or `answer_id` ≤ 0 → 400 `question_id and answer_id are required`.
   2. Question unknown (or lookup fails) or not in this quiz → 400 `question does not belong to quiz`.
   3. Answer not one of that question's → 400 `answer does not belong to question` (500 `load_answers_failed` `failed to load question answers`).
   4. Insert or replace the response for (attempt, question) (500 `update_attempt_failed` `failed to update attempt`).
7. Commit, then build the result (500 `build_results_failed`).

**The batch is atomic** **[changed Q-16]**: if any update fails, none is saved. An empty or missing `updates` is a successful no-op. There is no way to clear an answer.

**200** AttemptResult, correctness **hidden**, with `user_name` and all stored responses.

#### POST /api/quizzes/{quizId}/attempts/finish

No body is read.

1. ID. 2. Find the caller's attempt on this quiz (500 `get_attempt_failed`; none → 404 `attempt not found`). 3. If unfinished, finalize with `LEAST(now − start, limit)` (500 `finalize_attempt_failed`; if already finalized concurrently, re-read it **[changed N-3]**). 4. Build the result (500 `build_results_failed`).

**200** AttemptResult, correctness **revealed**, **no `user_name`**. Idempotent: repeating it returns the same finished attempt.

#### GET /api/quizzes/{quizId}/attempts/admin — all attempts

1. ID. 2. Admin check: `only admins can list all attempts`. 3. Unknown quiz → 404 (500 `get_quiz_failed`). 4. Load questions (500 `load_questions_failed`). 5. Finalize all expired attempts of the quiz (500 `finalize_attempts_failed` `failed to finalize attempts`) **[changed Q-8]**. 6. Load all attempts, finished or not, newest start first, then attempt id descending **[changed N-6]** (500 `list_attempts_failed` `failed to list attempts`). 7. Score each with the rule of 7.5 **[changed N-2]** (500 `load_responses_failed` `failed to load attempt responses`).

**200**

```json
{"attempts":[{"id_attempt":4,"user_id":2,"user_name":"Zed","user_email":"user@x.si","start_time":"…","time_taken_seconds":2,"score_achieved":1}]}
```

(`time_taken_seconds` omitted for unfinished. Note the field name `id_attempt`. `user_email` is the full email **[changed Q-17]**. There is no maximum score.)

#### GET /api/quizzes/{quizId}/attempt/{userId} — one user's attempt

1. `quizId`. 2. `userId` (400 `invalid_user_id`). 3. Admin check: `only admins can view user attempts`. 4. Load attempt; none → 404 `attempt not found` (500 `get_attempt_failed`). 5. If expired and unfinished, finalize (errors ignored). 6. Build the result (500 `build_results_failed`).

**200** AttemptResult, correctness **revealed** even if still in progress; `user_name` present except when this request finalized the attempt.

## 10. Live leaderboard

### 10.1 Leaderboard data

```json
{"quiz_id":5,"entries":[{"user_id":2,"email":"user@x.si","display_name":"Zed","achieved_points":1,"max_points":1,"time_taken_seconds":2}]}
```

- One entry per **finished** attempt, without paging or "top N".
- `max_points` is the same in all entries. `display_name` omitted if null or empty.
- Order: `achieved_points` descending, then `time_taken_seconds` ascending (missing counts as 999999), then `user_id` ascending **[changed N-6]**.

**Email redaction in the SSE stream** **[changed Q-6]**. Any user may watch any leaderboard, so the stream must not disclose addresses. In stream payloads (initial and pushed; **not** in the admin JSON of 10.5):

| Stored `displayName` | `email` | `display_name` |
|---|---|---|
| non-blank after trimming and without `@` | `""` | as stored |
| empty, null or blank | part of the email before the first `@` | as usual |
| contains `@` | part of the email before the first `@` | omitted |

`email` is always present and always a string. The frontend shows exactly the same names as before.

### 10.2 GET /api/quizzes/{quizId}/leaderboard/stream

1. Identity headers. 2. ID (400 `invalid_quiz_id`). 3. Unknown quiz → 404 (500 `get_quiz_failed`). These are ordinary JSON errors. 4. Finalize all expired attempts of the quiz (on failure log and continue) **[changed Q-8]**.

Then status **200** with headers `Content-Type: text/event-stream`, `Cache-Control: no-cache, no-transform`, `Connection: keep-alive`, flushed immediately. No processing limit and no write deadline.

Events:

The client MUST be subscribed to updates **before** the snapshot is computed, so that no change is lost in between. **[changed N-5]**

1. **Initial snapshot** immediately: `data: <leaderboard JSON>\n\n`. If computing it fails, log and keep the stream open without it.
2. **Update**: the same format, a full snapshot (not a delta), after each relevant database notification.
3. **Heartbeat** every 30 s: `: keep-alive\n\n`.

No `event:`, `id:` or `retry:` fields. The stream stays open until the client disconnects. Every write is flushed. There is no replay; a reconnecting client (the frontend uses exponential back-off from 1 s to 16 s) simply gets a new initial snapshot.

### 10.3 Notification pipeline

1. At startup, in the background, hold **one dedicated database connection** and `LISTEN leaderboard_update`. On error, retry after 5 s, forever. Issue `UNLISTEN` when giving the connection up.
2. Each notification payload is a quiz id; ignore unparsable payloads.
3. **Debounce per quiz** (leading-edge delayed): if no update is pending for the quiz, mark it pending and schedule one 100 ms later; further notifications in that window are absorbed. Clear the mark *before* computing, so later notifications schedule another round.
4. Compute the leaderboard (5 s limit; on failure log and drop).
5. Send it to every current subscriber of that quiz. A slow client must never block others: keep for each only the **latest** pending state, replacing an older unsent one. **[changed N-5]** An older computation must never overwrite the result of a newer one.
6. After every (re)established listening connection, recompute and push for all quizzes that have subscribers, because notifications may have been missed. Do nothing if there are none, and add no other extra pushes (test measurements take "the next event"). **[changed N-5]**

Target: the update reaches clients within about 200 ms of the database change.

A client may receive the same state twice; every message is complete, so this is harmless.

### 10.4 What does not push

Only the `time_taken` null → value transition pushes. Changes to names, question values or answers, deleted users or attempts, and quiz edits do not. An expired attempt pushes only when some request finalizes it.

### 10.5 GET /api/quizzes/{quizId}/leaderboard

**[changed Q-18]** (In the original this endpoint existed in the code but the stream route shadowed it, so it always answered 404.)

1. ID (400 `invalid_quiz_id`). 2. Admin check: `only admins can view the leaderboard`. 3. Unknown quiz → 404 `quiz not found` (500 `get_quiz_failed`). 4. Finalize all expired attempts of the quiz (500 `finalize_attempts_failed` `failed to finalize attempts`). 5. Compute (500 `get_leaderboard_failed` `failed to calculate leaderboard`).

**200** with the object of 10.1, full emails.

## 11. Data access, concurrency and consistency

- Use a connection pool; reserve one connection permanently for `LISTEN`. (The current pool is unbounded; with a bounded pool, size it for concurrent load plus the listener.)
- All SQL MUST be parameterised.
- Transactions are required for: quiz creation, question creation and update; saving answers (9.5); revoking a role (9.1); and every check-then-write on a quiz (next point).
- **Quiz state** **[changed N-4]**: update quiz, publish/unpublish, archive and all question changes lock the quiz row (`FOR UPDATE`) before checking state and attempts. Starting an attempt takes a shared lock (`FOR SHARE`) on that row. So a quiz cannot be edited just after it was published, nor started just after it was unpublished. Response codes are unchanged.
- Uniqueness races are resolved by constraints: email, display name, quiz title, (user, quiz) attempt, (attempt, question) response.
- Finalization is safe under concurrency because every variant only updates rows with `time_taken IS NULL`, and it serializes with answer saving through the attempt row lock.
- The service is horizontally scalable: each instance listens to the database itself and serves its own subscribers.
- Current read patterns issue one query per question and per attempt. That is not part of the contract; batching is fine if results and ordering are identical.

### 11.1 Query semantics that are easy to get wrong

```sql
-- attempt "is active"
now() < attempt.start_time + quiz.time_limit
-- user_name
COALESCE(NULLIF(u.displayName, ''), split_part(u.email, '@', 1))
-- whole seconds of an interval
EXTRACT(EPOCH FROM quiz.time_limit)::int
-- saving a response
INSERT ... ON CONFLICT (tk_Attempt, tk_Question) DO UPDATE SET tk_Answer = EXCLUDED.tk_Answer
```

`time_limit` is written as an interval of the given number of seconds.

## 12. API documentation endpoint

When enabled: `GET /swagger/doc.json` returns a Swagger 2.0 document of the API; `/swagger/index.html` serves Swagger UI; `/swagger/` redirects (301) to it; `/swagger` is 404. No signature or identity is needed. When disabled, these paths are 404. The document in `backend/docs/swagger.yaml` is partly inaccurate; this specification takes precedence.

## 13. What the frontend/BFF relies on

The BFF stays unchanged, so these MUST hold:

1. Signature exactly as in section 4; the BFF signs `lookup` and register calls without `X-User-Id`.
2. Login: `GET lookup` → 404 if unknown → `POST /api/users` → 409 tolerated, then lookup again. It reads `user.id` and `user.is_admin`.
3. Attempt page: `GET attempts` → 404 → `POST attempts` → 409 → `GET attempts`.
4. Saving answers treats `error == "attempt_finished"` as harmless.
5. 404 from quiz info, full quiz and attempt endpoints renders "not found".
6. 204 (or an empty body) for deletes.
7. SSE `data:` messages parse as the leaderboard object.
8. The countdown is computed from `attempt.start_time` (parsed as UTC) and `quiz.time_limit_seconds`; a missing `Z` would break it.
9. The BFF proxy forwards most request headers (including `Accept-Encoding`) and the response status, headers and body unchanged: **never compress** (3.3).
10. Admin screens derive quiz status from `publish_date` and `is_archived` in list responses, and use `scope=not_published` and `scope=archived`.
11. The result page redirects back to the attempt page unless `attempt.time_taken_seconds` is present, so a finished attempt MUST include it.
12. The BFF's registration call carries no identity headers, while its generic proxy always adds them. The backend uses this to refuse registration by signed-in users.
13. The leaderboard components call `entry.email.split("@")`, so `email` in stream entries MUST stay a string, even when empty.

## 14. Decisions on flaws of the original

Each known flaw was assessed. **Fix** = the body of this document describes the new behaviour. **Keep** = reproduce the original. None of the fixes needs a change to the frontend, the BFF or the database schema.

Three fixes (Q-7, Q-11, N-9) are product decisions: they forbid something the original allowed. They are marked "(product)" and can be reverted by removing the corresponding rule.

| # | Original behaviour | Decision | New behaviour, or why it is kept |
|---|---|---|---|
| Q-1 | Signature check skipped for loopback; forwarding headers trusted, so anyone could bypass it | Fix | No address-based exemption (4.3) |
| Q-2 | Trailing slash accepted on some paths only | Fix | Always an unknown path (3.2) |
| Q-3 | JSON field names case-insensitive | Fix | Exact match (3.5) |
| Q-4 | Signed fields concatenated without separators | Keep | The BFF does the same; signatures never reach browsers |
| Q-5 | Method not signed; no replay protection | Keep | Needs a BFF change; a replay cache would reject identical legitimate requests. Keep the backend port private |
| Q-6 | Any user can stream any leaderboard, with everyone's full email | Fix (emails) | Access stays open, because the UI shows it to all users; emails redacted (10.1) |
| Q-7 | Unpublish, then edit, destroys past responses and alters scores | Fix (product) | A quiz with attempts cannot be edited (7.2). Cost: a typo in such a quiz cannot be corrected |
| Q-8 | Expired attempts invisible until their owner touches them | Fix | Finalized when read (7.3) |
| Q-9 | Time limits of 24 h or more wrap around | Fix | Limited to under 24 h (7.3, 9.3) |
| Q-10 | Empty display name stored at registration | Keep | The BFF never sends one |
| Q-11 | Deleting an admin account deletes their quizzes and others' attempts | Fix (product) | 409 while the user owns quizzes (9.1) |
| Q-12 | `not_published` includes published quizzes | Keep | The admin UI depends on it |
| Q-13 | Full quiz answers 404 before the admin check | Fix | Admin check first (9.3) |
| Q-14 | Publish date offset discarded | Fix | Converted to UTC (9.3) |
| Q-15 | Unknown quiz: archive gives 500, delete gives 204 | Fix archive, keep delete | Archive gives 404; delete stays idempotent |
| Q-16 | Answer batch partly applied; answers can be saved after finishing | Fix | One transaction with a row lock (9.5) |
| Q-17 | Admin attempt list lacks `user_email`, which the frontend type declares | Fix | Added (9.5) |
| Q-18 | Leaderboard JSON endpoint unreachable | Fix | 200 for admins (10.5) |
| Q-19 | Over-long strings, unknown category, unknown caller give 500 | Fix | 400 / 404 (3.4) |
| N-1 | Any signed-in user can create accounts through the proxy, reserving emails and names | Fix | 403 (9.1) |
| N-2 | Admin attempt list scores differently from everything else | Fix | One rule (7.5) |
| N-3 | A finished attempt can be returned without `time_taken_seconds` | Fix | Re-read (7.3) |
| N-4 | Quiz state checked, then changed without a lock | Fix | Row locks (11) |
| N-5 | Live updates can be lost | Fix | Subscribe first, keep latest, resync (10.2, 10.3) |
| N-6 | Unstable order on ties | Fix | Deterministic tie-breaks |
| N-7 | Unlimited request body, read before the signature check | Fix | 1 MiB (4.3) |
| N-8 | Admin rights come from the session, not the database | Keep | A fix belongs in the BFF, and tests depend on the header |
| N-9 | The last admin can revoke their own rights | Fix (product) | 409 `last_admin` (9.1) |
| N-10 | Processing limit (15 s) longer than write limit (10 s), so slow requests are dropped | Fix | 8 s processing limit (2.4) |
| N-11 | Server errors are not logged | Fix | One log line per 5xx (3.4) |

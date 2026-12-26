# Existing tests applicable to a re-implemented backend

These are the existing tests and measurement scripts that do not depend on the backend's programming language, and so can check a new backend against [original_specification.md](original_specification.md). No tests were written for this document.

**Go unit tests are excluded**: everything under `backend/private/tests/`, `ZK_NALOGE/ZK-naloga2/` and `ZK_NALOGE/ZK_naloga8/patrik/koda_in_dokazi/integrity_b3_test.go`. So are static code measurements (naloga 9 and 10, SonarQube, `meritev-m01.ps1`, `meritve-go*.sh`), which measure source code, not behaviour.

**Run status:** the browser and load suites are wired into CI ([.github/workflows/ci.yml](../.github/workflows/ci.yml)) but had **not been executed** when this was written: the fork has no Firebase or test-account secrets. Treat "how it runs" as the configured procedure, not as a proven baseline. **Run the whole set against the original Go backend first**, so that new failures can be told apart from existing ones. The new backend deliberately differs from the original in places; section 5 lists which results should change.

## 1. Overview

| # | Suite | Tool | Reaches the backend via | Value for the backend | CI job |
|---|---|---|---|---|---|
| 1 | Shared functional suite (naloga 5, Patrik) | Playwright | browser → BFF, plus direct DB | high | `e2e-patrik` |
| 2 | Omar's scenarios (naloga 5) | Playwright | browser → BFF, plus DB | high | `e2e-omar` |
| 3 | Ismar's scenarios (naloga 5) | Playwright | browser → BFF | high | `e2e-ismar` |
| 4 | Omar's additional tests (naloga 6) | Playwright | BFF, DB, one direct call | high | `e2e-omar` |
| 5 | Ismar's error reproductions (naloga 6) | Playwright | BFF (errors mocked) | low (tests frontend) | `e2e-ismar` |
| 6 | Patrik's functional and security measurements (naloga 8) | Playwright, Node | BFF, **direct signed calls**, DB | very high | `e2e-patrik` |
| 7 | Omar's M05 and M07 (naloga 8) | Playwright, autocannon | BFF | medium | `e2e-omar` |
| 8 | Ismar's quality measurements (naloga 8) | Node, Playwright, k6 | **direct signed calls**, BFF, DB | very high | `e2e-ismar` |
| 9 | Quiz listing load test (system testing) | k6 | BFF | performance | `load-tests` |
| 10 | Spike and soak tests (naloga 4) | k6, autocannon | BFF | performance (category list only) | `load-tests` |
| 11 | Manual test cases (naloga 3) | by hand | browser | reference | none |

Best direct evidence of backend correctness: suites **8** and **6** (they call the backend API and inspect the database), then **1 to 4**.

## 2. What the tests require from a new backend

Satisfy these, or the tests must be adapted:

1. **Docker Compose service `backend`** built from `./backend`, listening on **8080 with HTTPS** (self-signed), health check `GET /swagger/doc.json`. Suites 4 and 6 call `https://localhost:8080` directly; suite 10 expects Compose services `next`, `backend`, `postgres`.
2. **The database schema of [schema.sql](schema.sql)** (specification section 6). The new backend does not create it, so the test setup must. Suites 1, 2, 4, 6 and 8 read and write tables directly (seed, truncate, assertions), and suite 8 checks that `schema_migrations` reads version `4`, not dirty (the script creates that row), and temporarily adds its own trigger.
3. **`backend/.env`** with the variables of specification 2.1. Test scripts read `HMAC_SECRET`, `DB_*` and `SERVER_PORT` from it, and CI creates it from `backend/.env.example`.
4. **The exact signature scheme** (section 4): several scripts sign requests themselves.
5. **Plain HTTP on port 18081** with database `quizio_ismar_e2e` for suite 8 (and 3 and 5 as configured in CI). The backend must listen on a non-loopback interface, because the authenticity measurement calls it through the machine's network address.
6. **Go-specific launch and setup commands that must be replaced** (these are harness code, not test logic):

| Where | Command | Purpose |
|---|---|---|
| `ci.yml`, job `e2e-ismar` | `actions/setup-go`, `go build ./cmd/server`, `quizio-server migrate` | build the backend, create the tables in `quizio_ismar_e2e`, start on 18081. Replace the migrate step with `psql -f schema.sql` |
| `ZK_NALOGE/ZK_naloga8/ismar/skripte/serve.mjs` | `go run ./cmd/server` | start backend and frontend locally |
| `ZK_NALOGE/ZK_naloga8/ismar/skripte/prepare-clean.mjs` | `go run ./cmd/server migrate` | prepare the clean database (TB-2 only); load `schema.sql` instead |
| `ZK_NALOGE/ZK_naloga8/ismar/skripte/run.mjs` | `go version` | recorded as environment metadata; fails if Go is not installed |
| `ci.yml`, job `backend` | Go lint, build and unit tests | to be replaced by the new language's equivalent |
| `docker-compose.yml` | the backend container runs `migrate` on start | every suite that uses Compose gets its tables this way. Load `schema.sql` through the `postgres` service instead (specification 2.5) |

## 3. Common setup

- Node.js 24, Docker with Compose, k6 (suites 8 to 10). Suite 8 also needs Go today (see above).
- A Firebase project and, for Supabase-backed features, Supabase keys, in `next/.env.local`.
- `backend/.env` with the same `HMAC_SECRET` as `next/.env.local`.
- Test accounts per suite (passwords are not in the repository).
- In CI, `.github/scripts/ci-env.sh` writes `backend/.env`, `next/.env.local` and `testing/.env`.

| CI secret group | Secrets |
|---|---|
| Firebase and Supabase (all suites) | the `NEXT_PUBLIC_FIREBASE_*`, `FIREBASE_*` and `SUPABASE_*` entries of `ci.yml` |
| Shared suite, load tests | `TEST_PASSWORD` |
| Omar | `OMAR_ADMIN_PASSWORD`, `OMAR_USER_A_PASSWORD`, `OMAR_USER_B_PASSWORD` |
| Ismar | `ISMAR_ADMIN_PASSWORD`, `ISMAR_USER_PASSWORD` |

A CI E2E job is skipped, with a warning, when its secrets are missing, so **a green pipeline does not mean these tests ran**. The E2E jobs run on every branch push; `load-tests` and M07 only on manual dispatch.

Start the application for suites 1, 2, 4, 6, 7, 9 and 10:

```bash
docker compose up -d --build --wait
```

**Warning:** suite 1 and the seed and purge scripts delete all application data in the database they point at, except categories. Run them only against a disposable database.

## 4. The suites

All `npx playwright` commands run from `testing/functional_testing` after `npm ci` and `npx playwright install --with-deps chromium` (plus `firefox` for suite 4).

### 4.1 Shared functional suite

- **Files:** `testing/functional_testing/tests/`, with `seed/`, `support/`.
- **Covers:** theme and language preferences; quiz creation (full and minimal, stored values checked in the database, drafts hidden from the public list); attempt history and statistics; anonymous access blocked.
- **Backend behaviour exercised:** users me and preferences, category list, create quiz, quiz list, submissions, scoring.
- **Config:** `testing/.env` (`TEST_EMAIL`, `TEST_PASSWORD`, `DATABASE_URL`, `BASE_URL`). The Firebase account must exist; the seed creates the backend user as admin.
- **Run:** `npm run functional_tests` from the repository root, or `npx playwright test`.
- Some cases mock server errors in the browser (TC-01-06, TC-02-09) and so do not test the backend.

### 4.2 Omar's scenarios

- **Files:** `testing/functional_testing/omar/`.
- **Covers:** a normal user cannot publish a quiz; an attempt finishes automatically when time runs out; the leaderboard updates over SSE without reload.
- **Config:** `omar/.env` with three passwords; accounts prepared with `node testing/functional_testing/omar/prepare-accounts.mjs` (needs `next/` dependencies installed).
- **Run:** `npx playwright test --config omar/playwright.config.ts`.

### 4.3 Ismar's scenarios

- **Files:** `testing/functional_testing/ismar/`.
- **Covers:** publishing a draft makes it visible to a user; manual submission gives the expected 2/5 score; an attempt resumes after the tab is closed.
- **Config:** frontend on **3001**, backend on **18081**, database `quizio_ismar_e2e`, two users inserted directly into `quizio."User"`, `ismar/.env` with their credentials. The exact preparation is in the `e2e-ismar` job.
- **Run:** `npx playwright test --config ismar/playwright.config.ts`.

### 4.4 Omar's additional tests (naloga 6)

- **Files:** `ZK_NALOGE/ZK_naloga6/omar/testi/`; five tests, each on Chromium and Firefox.
- **Covers:** direct access control with the database verified unchanged; an unsigned direct archive call is rejected (401 or 403); logout and Back; refresh, reopen, two tabs and connection loss; answering at the deadline with concurrent manual and automatic finish; concurrent finishes, SSE reconnection, ranking order and no duplicates.
- **Run:** `npx playwright test --config ../../ZK_NALOGE/ZK_naloga6/omar/testi/playwright.config.ts`.
- **Known failures recorded by the author** (`JIRA_NAPAKE.md`, `POROCILO.md`):
  - *Backend:* `GET /api/proxy/quizzes/{id}/leaderboard` expects 200 but gets 404 from the original (soft assertion, so the test fails). The specification fixes this (**Q-18**), so it must pass with the new backend.
  - *Frontend:* in Firefox the UI can stay on the attempt page after a timeout finish.

### 4.5 Ismar's error reproductions (naloga 6)

- **Files:** `testing/functional_testing/ismar/errors.spec.ts`.
- They replace save and finish responses with a mocked 500 and **assert the faulty frontend behaviour** that was reported. They pass while the frontend defect exists and say little about the backend.
- **Run:** as 4.3, with `--config ismar/errors.config.ts`.

### 4.6 Patrik's measurements (naloga 8)

- **Files:** `ZK_NALOGE/ZK_naloga8/patrik/koda_in_dokazi/`.
- `A-funkcionalnost.spec.ts`, `A3-nadaljevanje.spec.ts`: the whole feature list end to end (create, edit, publish, image question, AI generation, solve, server-side timer after closing the tab, automatic submission, live leaderboard order, history, profile, admin review, archive and delete, session security). F08 needs Gemini and image features need Supabase.
- `B-varnost.spec.ts`: B1 entry points without a session; B2 administrator operations attempted by a normal user, both through the BFF and as **signed direct calls with `X-User-IsAdmin: false`**, with database checksums.
- `meritev-b3-api.mjs`: twelve tampered requests against `https://localhost:8080` plus the forwarded-header bypass (Q-1).
- **Run** (from `testing/functional_testing`, with `NODE_PATH` set to its `node_modules`):

```bash
npx playwright test --config ../../ZK_NALOGE/ZK_naloga8/patrik/koda_in_dokazi/playwright.config.ts
```

- `meritev-b3-api.mjs` is **not in CI**; run it from the repository root with `node ZK_NALOGE/ZK_naloga8/patrik/koda_in_dokazi/meritev-b3-api.mjs`. It overwrites the recorded result in `koda_in_dokazi/dokazila/B3-zivi-api.txt`.
- `meritev-e3-vzorec.sh` (not in CI) stops the database and the backend and shows how errors are reported; it assumes a Compose project named `quizio-n8p`.
- These are **measurements**: several parts print and save results instead of failing. Compare the logged percentages with the report (`patrik/POROCILO.md`), allowing for section 5.

### 4.7 Omar's M05 and M07 (naloga 8)

- **M05** (`M05.spec.ts`): a saved answer is restored after closing the tab.
- **M07** (`M07.spec.ts`, `meritev-m07.cjs`): capacity of the category list with autocannon; needs `npm ci` in `ZK_NALOGE/ZK_naloga4/omar`. Manual CI runs only.
- **Config:** as 4.2 (`omar/.env`). `pripravi-lokalne-uporabnike.mjs` can prepare the users directly in the database.
- **Run:** `npx playwright test --config ../../ZK_NALOGE/ZK_naloga8/omar/playwright.config.ts M05.spec.ts` (or `M07.spec.ts`).

### 4.8 Ismar's quality measurements (naloga 8)

- **Files:** `ZK_NALOGE/ZK_naloga8/ismar/skripte/`.
- The most backend-focused set. The metrics call the backend with signed requests (using the BFF's own `request-integrity.ts`) and verify database state:

| Metric | Checks |
|---|---|
| FC-1 | scoring and ranking correctness, including a response pointing to a foreign answer |
| FC-2 | attempt timing: duplicate start, late answer, finalization of an abandoned attempt |
| AU-1 | signature verification: ten tampered requests rejected with 401 and no change, plus positive controls |
| IN-1 | integrity of protected write operations (create, update, delete, publish, archive, roles, questions) |
| CA-1 | capacity and performance measurement |
| TB-1 | time behaviour of the live leaderboard, using a temporary database trigger |
| TB-2 | load on the quiz list; needs a separate clean database (`prepare-clean.mjs`, `serve.mjs clean`) |

- **Run:** backend and frontend as in 4.3 (CI job, or `node ZK_NALOGE/ZK_naloga8/ismar/skripte/serve.mjs`), then:

```bash
N8_OUTPUT=runs/my-run node ZK_NALOGE/ZK_naloga8/ismar/skripte/run.mjs FC-1 FC-2 AU-1 IN-1 CA-1 TB-1
```

- The output directory must be new or empty. The scripts refuse to run unless the database name, ports and Firebase project id (`quizio-4d0c9`) match their guards, so another Firebase project requires editing `common.mjs`.
- The process exits non-zero only for an **invalid** run. A metric can report `FAIL` and still exit 0: read the JSON files in `ZK_NALOGE/ZK_naloga8/ismar/dokazila/runs/`. `TB-2` is not run in CI.
- `arhiv_pred_revizijo/` is a superseded copy; do not run it.

### 4.9 Quiz listing load test

- **Files:** `testing/system_testing/`.
- k6 with 50 virtual users on `/quizzes` for 2 minutes; thresholds p95 < 500 ms, failures < 1 %, checks > 99 %.
- **Run:** from `testing/system_testing`, `npm ci` then `npm run test:load` (purges, seeds, runs, purges). Needs `testing/.env` including `FIREBASE_API_KEY`.

### 4.10 Spike and soak tests (naloga 4)

- **Files:** `ZK_NALOGE/ZK_naloga4/ismar/load_test.js` (k6: 1 → 20 users spike; p95 < 500 ms, < 1000 ms during the spike; failures < 1 %) and `ZK_NALOGE/ZK_naloga4/omar/soak-test.mjs` (autocannon: 10 requests/s, three 2-minute phases; p95 ≤ 1500 ms, failures ≤ 1 %, no drift over 1.5×; samples container statistics).
- Both request only `GET /api/proxy/categories` on `localhost:3000` with a session cookie in `QUIZIO_SESSION`. The `load-tests` job shows how to obtain one.
- **Run:** `k6 run --include-system-env-vars ZK_NALOGE/ZK_naloga4/ismar/load_test.js`; `npm ci && npm run test:soak` in `ZK_NALOGE/ZK_naloga4/omar`.

### 4.11 Manual test cases (naloga 3)

Written ISO/IEC/IEEE 29119-3 cases in `ZK_NALOGE/ZK_naloga3/` (`patrik/TC-01..03`, `omar/OMR-FT-01..03`, `ismar/ISM-FT-01..03`). Suites 1 to 3 automate them; use them as readable acceptance criteria.

## 5. Expected differences from the original backend

These results should change with the new backend. They follow from deliberate fixes (specification section 14); everything else should match the original. Predicted from reading the code and tests, **not from running them**.

| Suite | Check | Original | New |
|---|---|---|---|
| 4 | `additional.spec.ts`, leaderboard as JSON (soft assertion) | fails, 404 | passes, 200. The assertions that follow it now run: two entries, full emails, correct order (Q-18) |
| 4 | `additional.spec.ts`, unsigned direct call must get 401 or 403 | holds only if the backend does not see the caller as `127.0.0.1` | holds in every setup (Q-1) |
| 6 | `meritev-b3-api.mjs`, unsigned calls with `X-Real-IP` or `X-Forwarded-For: 127.0.0.1` (printed, not scored) | 200 | 401 (Q-1) |
| 6 | `meritev-b3-api.mjs`, changed HTTP method (case 12) | not rejected, score 11/12 | unchanged (Q-5 is kept) |
| 6 | `meritev-e3-vzorec.sh`, is a server error logged | no | yes (N-11) |

## 6. What these tests do not prove

Passing everything does **not** show conformance to the specification. The tests are mostly end-to-end through the UI, so large parts of the contract have little or no language-independent coverage, for example:

- most validation messages, error codes and validation order;
- request decoding rules (unknown fields, types, empty body);
- paging, filtering and sorting parameters of the lists;
- user registration conflicts, role changes and account deletion cascades;
- locking rules in each quiz state, scheduled publishing, unpublishing;
- leaderboard debounce, heartbeat and reconnection of the database listener;
- configuration errors and startup behaviour.

**Deliberate changes are largely untested.** Apart from Q-1 and Q-18 (section 5), no existing test checks any of the fixes in specification section 14, such as the edit lock on attempted quizzes, email redaction in the live leaderboard, atomic answer saving or the last-admin rule.

Some of this is covered only by the excluded Go unit tests. How to close the gap is a decision for the implementation plan.

AGENTS.md is a symlink to this file — edit CLAUDE.md, not AGENTS.md.

## Hard rules

Skills must not write to `context/archive/`. Archived changes are immutable; if a resolved target path starts with `context/archive/`, abort with: "This change is archived. Open a new change with `/10x-new` instead."

### Roadmap boundaries

- Default to vertical slices: user-visible outcomes that cross UI, data, business logic, and integrations.
- Horizontal work is allowed only as a bounded enabler that names the downstream vertical milestone it unlocks.
- Avoid orphan horizontal work such as "build the whole database", "build all API endpoints", or "design the whole UI" before the first user-visible flow.
- Roadmap is not a calendar estimate. Do not invent dates, story points, or sprint velocity unless the user explicitly asks for a separate planning artifact.

## Foundation paths

- `context/foundation/tech-stack.md` — input (Lesson 2 hand-off, hard constraints)
- `context/foundation/prd.md` — input (Lesson 1 hand-off, soft weights)
- `context/foundation/infrastructure.md` — output (the third foundation contract)
- `context/deployment/deploy-plan.md` — output of Plan Mode deploy (audit trail of "what was supposed to happen")
- `context/foundation/lessons.md` - recurring rules and pitfalls
- `docs/reference/contract-surfaces.md` — load-bearing names registry
- `context/foundation/roadmap.md` - sequence of tasks to implement. preparation, edge-to-edge slices, dependencies, blockers, unknowns. Not an execution plan itself, only a base for making one.
- `context/changes/<change-id>/plan.md` - per-change implementation plan. Architecture of a single slice, steps to execute, files.
- `context/changes/<change-id>/change.md` - change identity
- `context/changes/<change-id>/plan.md` - implementation contract
- `context/changes/<change-id>/plan-brief.md` - compressed handoff

## Commands

- `npm run dev` — start dev server (Cloudflare workerd runtime)
- `npm run build` — production build (SSR via `@astrojs/cloudflare`)
- `npm run preview` — preview production build
- `npm run lint` — ESLint with type-checked rules
- `npm run lint:fix` — auto-fix lint issues
- `npm run format` — Prettier (includes prettier-plugin-astro + prettier-plugin-tailwindcss)
- `npm run smoke` — dependency-free auth-flow smoke test (`scripts/smoke.mjs`) against a running server, `BASE_URL` env (default `http://localhost:4321`). Run after dependency upgrades; CI runs it against the production preview with a local Supabase.
- `bash scripts/backup-prod.sh <local|linked>` — full encrypted backup (roles, schema, data incl. `auth.*`/`storage.*`, managed-schema objects, `note-images` files) from the dev stack (`local`) or production (`linked`). Run from the repo root; needs Docker, `gpg`, and for `linked` `npx supabase login` plus the DB password (prompted, hidden). Writes `<BACKUP_ROOT>/<target>-<UTC timestamp>.tar.gz.gpg` and a PII-free `.manifest.txt` (`BACKUP_ROOT` defaults to `~/backups/noteitdown`, must be outside the repo); the gpg passphrase is asked via pinentry. Restore: `docs/runbooks/backup-restore.md`. A failed run deletes its plaintext working folder unless `KEEP_WORK=1`.
- `npm run test:unit` — Vitest unit suite (`src/**/*.test.ts`). No external services required.
- `npm run test:hooks` — Vitest `hooks` project (`tests/hooks/`): proves the agent hooks below against stubbed eslint/vitest in a temp git repo. Needs `jq`, git ≥ 2.31 and bash ≥ 4 (hooks too), no Supabase.
- `npm run test:integration` — Vitest integration suite (`tests/integration/**/*.test.ts`). Requires local Supabase running (`npx supabase start`); refuses to run against a non-local `SUPABASE_URL` and fails loudly (not silently) if Supabase isn't reachable.
- `npm run test:http` — Vitest `http` project (`tests/http/`): raw-HTTP route-guard matrix (anonymous and signed-out access to every page and API route) plus a signed-in forged-ID matrix (`forged-id.test.ts`: user B on user A's ids) against its own production preview on port 4323. Requires local Supabase and a fresh `npm run build`; fails loudly when either is missing.
- `npm test` — runs the unit, hooks and integration projects; not `http` (needs a build) and not e2e.
- `npm run test:e2e` — Playwright (Chromium) browser scenarios in `tests/e2e/` (auth session, note CRUD with the relation-change notice, memory-map click, forged note URL, dashboard grouping/search, map search (`map-search.spec.ts`, 2 auth calls), landing page copy (`landing.spec.ts`, 0 auth calls)) against the production preview on port 4322, which Playwright starts itself. Requires local Supabase and a fresh `npm run build`; first run needs `npx playwright install chromium`. Fails loudly (preflight error naming Supabase) when Supabase or env is missing.
- `npm run test:screenshots` — on-demand Playwright `screenshots` project (`tests/e2e/screenshots/*.shot.ts`), not part of `test:e2e`/CI. Same prerequisites as e2e (local Supabase, fresh build). Label the run with `SHOT_LABEL` (default `adhoc`); PNGs land in `.screenshots/theme/<SHOT_LABEL>/` (git-ignored).

Full testing command reference with prerequisites: `TESTING.md`.

`scripts/smoke.mjs` remains a smoke check only, not a substitute for the Vitest suites or the Playwright e2e scenarios above (README says so explicitly).

Agent hooks (Claude Code; scripts in `.claude/hooks/`, registered in `.claude/settings.json`): after every Write/Edit, `lint-edited-file.sh` runs eslint (check-only) and `related-tests.sh` runs `vitest related <file> --run --project unit` on the edited file; at end of turn `end-of-turn.sh` (Stop) sweeps all changed and untracked files with one eslint and one related-tests run, skipping when nothing changed since the last green sweep. Failures exit 2 with stderr fed back to the agent. Restart the session after editing `settings.json`; use `/hooks` to inspect.

Pre-commit hooks: husky + lint-staged runs `eslint --fix` on `*.{ts,tsx,astro}` and `prettier --write` on `*.{json,css,md}`.

ESLint uses `tseslint.strictTypeChecked` + `stylisticTypeChecked` (stricter than the default recommended config), with `no-console: "warn"`, unused-vars ignored via `^_` prefix, and `no-misused-promises` allowing void-returning handlers (e.g. `onClick={asyncFn}`). Prettier: 120 print width, double quotes, trailing commas everywhere.

## Architecture

**Astro 7 SSR app** with React 19 islands, Tailwind 4, Supabase auth, and shadcn/ui components. Deployed to Cloudflare Workers.

### Rendering mode

Full server-side rendering (`output: "server"` in astro.config.mjs). All pages are server-rendered by default. API routes must export `const prerender = false`.

Integrations: `@astrojs/react`, `@astrojs/cloudflare`, `@astrojs/sitemap`.

### Auth flow

- `src/lib/supabase.ts` — creates a Supabase SSR client using `@supabase/ssr` with cookie-based sessions. Uses `astro:env/server` for `SUPABASE_URL` and `SUPABASE_KEY` (server-only secrets declared `optional: true` in astro.config.mjs `env.schema` — a missing value fails at runtime, not at build time).
- `src/middleware.ts` — runs on every request, resolves the current user, attaches to `context.locals.user`. Redirects unauthenticated users away from routes listed in `PROTECTED_ROUTES` (`src/lib/protected-routes.ts`; `isProtectedPath` matches the exact path or path + `/`).
- API endpoints: `src/pages/api/auth/{signin,signup,signout}.ts`
- Auth pages: `src/pages/auth/{signin,signup,confirm-email}.astro`
- Protected page example: `src/pages/campaigns/[campaignId]/index.astro`

### Key conventions

- **Path alias**: `@/*` maps to `./src/*` (tsconfig paths).
- **Astro components** for static content/layout; **React components** only when interactivity is needed.
- **Tailwind class merging**: use the `cn()` helper from `@/lib/utils` (clsx + tailwind-merge) for conditional/merged class names. Do not concatenate class strings manually.
- **shadcn/ui**: components live in `src/components/ui/`, "new-york" style variant. Install new ones with `npx shadcn@latest add [name]`.
- **API routes**: use uppercase `GET`, `POST` exports; validate input with zod.
- **Supabase migrations**: `supabase/migrations/` using naming format `YYYYMMDDHHmmss_short_description.sql`. Always enable RLS on new tables with granular per-operation, per-role policies.
- **React**: no Next.js directives ("use client" etc.). Extract hooks to `src/components/hooks/`.
- **Colors**: only through semantic tokens and the primitives in `src/components/ui/` (`buttonVariants`, `cardVariants`, `badgeVariants`, `alertVariants`); no Tailwind palette classes or hex/rgb literals. Token values live only in `src/styles/global.css`. Guard: `src/styles/theme-guard.test.ts` (unit project).
- **Services/helpers** go in `src/lib/` (or `src/lib/services/` for extracted business logic).
- **Shared types** (entities, DTOs) go in `src/types.ts`.
- Pinned majors: Astro 7, React 19, Tailwind 4, TypeScript 6, ESLint 10 (flat config), Vitest 5, zod 4, @astrojs/cloudflare 14. Before using a framework API you have not seen in this repo, look it up via Context7 — do not rely on memory.
- Astro: secrets only via `astro:env/server` (declared in `astro.config.mjs` `env.schema`); build mode via `import.meta.env.DEV` / `PROD` / `SSR`. Do not use `Astro.locals.runtime.env` or `import.meta.env.SUPABASE_*`. Fonts use the stable top-level `fonts` config — no `experimental` flags.
- Tailwind 4: there is no `tailwind.config.*`. Tokens live in `src/styles/global.css` under `@theme inline`. Do not add `@tailwind base/components/utilities`, `theme.extend`, or a JS config file.
- zod 4: use `z.email()`, `z.url()` top-level formats and `error` (not `message`/`errorMap`) for custom messages; check Context7 before using v3-era APIs.
- ESLint 10: flat config only (`eslint.config.js`); never add `.eslintrc*`.
- The Supabase client has no generated `Database` types. Every service function in `src/lib/services/` that reads rows must map the result into an explicit type from `src/types.ts` before returning — never return raw `data` or `any`. For new aggregates (counts, sums such as per-user image usage) parse with zod (`z.object({ ... })`) so a renamed column or null aggregate fails loudly instead of returning 0.
- Scope every query by RLS **and** by the explicit owner/campaign filter the existing services use; any new per-user query gets a case in `tests/http/forged-id.test.ts`.
- Server code runs in workerd, not Node: no filesystem, no native addons, no long-lived in-memory state between requests. Before adding an npm dependency used on the server, confirm it is pure JS/WASM and Workers-compatible, then verify with `npm run build && npm run preview` (not only `npm run dev`).
- Postgres extensions (e.g. `pg_trgm` for fuzzy matching) are enabled in a migration with `create extension if not exists <name> with schema extensions;` — never by hand in the dashboard.
- Server-side `console.error` output is captured by Cloudflare Workers Logs (`observability.enabled` in `wrangler.jsonc`) — that is the operator-only channel for production failure detail. Route all DB-failure handling through one shared helper in `src/lib/` (do not add new ad-hoc `console.error` + `eslint-disable` pairs); the helper logs the detail, returns the accurate status code with the generic user message, and includes extra detail in the response body only when `import.meta.env.DEV` is true. Production responses never contain stack traces, SQL, table or column names.

### Environment

- Node.js v22.14.0 (see `.nvmrc`)
- Env vars: `SUPABASE_URL`, `SUPABASE_KEY` (copy `.env.example` to `.env` for Node, or `.dev.vars` for Cloudflare local dev)
- Local Supabase: `npx supabase start` (requires Docker)
- Cloudflare local dev: secrets go in `.dev.vars` (gitignored)
- Deploy: `npx wrangler deploy` (requires Cloudflare account + `wrangler` auth)

## CI

GitHub Actions workflow (`.github/workflows/ci.yml`) runs on every push and PR to `main`, and on demand via `workflow_dispatch` (Actions → CI → Run workflow, or `gh workflow run ci.yml --ref <branch>`):

- `ci` — `npx astro sync`, lint, unit tests, hook proof (`npm run test:hooks`), `npx astro check`, then build. Requires `SUPABASE_URL` and `SUPABASE_KEY` repository secrets.
- `local-stack` — starts local Supabase (CLI pinned), runs integration tests, builds, runs `npm run test:http`, runs `npm run test:e2e` (uploads a `playwright-report` artifact with traces on failure), then `npm run smoke` against a preview on port 4321. No secrets needed.
- `deploy` — `npx wrangler deploy`, only on push to `main` after `ci` and `local-stack` pass; dispatched runs never deploy.

<!-- BEGIN @przeprogramowani/10x-cli -->

### Foundation paths used by this lesson

- `AGENTS.md` / `CLAUDE.md` (and per-area variants) — `/10x-agents-md` output
- `context/foundation/lessons.md` — `/10x-lesson` output (append-only register, consumed by future planning/review skills)
- `context/foundation/prd.md`, `context/foundation/tech-stack.md` — inputs from earlier lessons, still present
- `docs/reference/contract-surfaces.md` — load-bearing names registry (scaffolded by `/10x-init`)

## Triage

### Triage discipline

- Severity says how bad the finding is. Impact says how much the decision matters now.
- Valid outcomes: fix now, fix differently, skip, accept as risk, record as recurring rule (`/10x-lesson`), disagree.
- Fix critical findings. Do not burn hours on low-impact observations just because the agent found them.
- Conscious skipping of low-impact findings is a valid review outcome, not negligence.
- If you disagree with a finding, record why. Wrong agent reasoning is also signal.

## Subagents usage

For implementation purposes with subagents aim to use Sonnet with Medium effort. For research and planning use Sonnet with High effort. Inform which subagent do you plan to instantiate.
<!-- END @przeprogramowani/10x-cli -->

## Creating, planning, implementing changes

All new changes should end up in their own branch. Merging with main should be done after completed implementation review or after archiving.

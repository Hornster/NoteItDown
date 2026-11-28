# NoteItDown

A TTRPG notepad that makes relations managing and data recall easy. Notes are linked by exact name and shown on a memory map.

## Tech Stack

- [Astro](https://astro.build/) v7 - Modern web framework with server-first rendering
- [React](https://react.dev/) v19 - UI library for interactive components
- [TypeScript](https://www.typescriptlang.org/) v6 - Type-safe JavaScript
- [Tailwind CSS](https://tailwindcss.com/) v4 - Utility-first CSS framework
- [Supabase](https://supabase.com/) - Authentication and backend-as-a-service
- [Cloudflare Workers](https://workers.cloudflare.com/) - Edge deployment runtime

## Prerequisites

- Node.js v22.14.0 (as specified in `.nvmrc`)
- npm (comes with Node.js)

## Getting Started

1. Clone the repository:

```bash
git clone https://github.com/Hornster/NoteItDown.git
cd NoteItDown
```

2. Install dependencies:

```bash
npm install
```

3. Set up Supabase and configure environment variables — see [Supabase Configuration](#supabase-configuration) below.

4. Create a `.dev.vars` file for local Cloudflare dev secrets:

```bash
cp .env.example .dev.vars
```

5. Run the development server:

```bash
npm run dev
```

## Available Scripts

- `npm run dev` - Start development server (Cloudflare workerd runtime)
- `npm run build` - Build for production
- `npm run preview` - Preview production build
- `npm run lint` - Run ESLint with type-checked rules
- `npm run lint:fix` - Auto-fix ESLint issues
- `npm run format` - Run Prettier
- `npm run smoke` - Smoke test the auth flow against a running server (`BASE_URL`, defaults to `http://localhost:4321`)
- `npm run test:unit` - Run the unit test suite (Vitest, no external services required)
- `npm run test:integration` - Run the integration test suite against local Supabase (needs `npx supabase start`)
- `npm run test` - Run both suites

## Project Structure

```md
.
├── src/
│ ├── layouts/ # Astro layouts
│ ├── pages/ # Astro pages
│ │ └── api/ # API endpoints
│ ├── components/ # UI components (Astro & React)
│ └── assets/ # Static assets
├── public/ # Public assets
├── wrangler.jsonc # Cloudflare Workers config
```

## Supabase Configuration

This project uses [Supabase](https://supabase.com/) for authentication. Environment variables are declared via Astro's `astro:env` schema and are treated as **server-only secrets** — they are never exposed to the client.

### First-time setup (local, no cloud project needed)

Requires [Docker](https://www.docker.com/) and ~7 GB RAM.

1. Create your `.env` file:

```bash
cp .env.example .env
```

2. Initialize the local Supabase project (creates a `supabase/` config folder):

```bash
npx supabase init
```

3. Start the local stack (downloads Docker images on first run):

```bash
npx supabase start
```

4. Copy the credentials printed by the CLI into your `.env` and `.dev.vars`:

```
SUPABASE_URL=http://127.0.0.1:54321
SUPABASE_KEY=<anon key from CLI output>
```

5. To stop the stack when done:

```bash
npx supabase stop
```

The local Studio UI is available at `http://localhost:54323`.

Database schema lives in `supabase/migrations/` and is applied automatically by `npx supabase start` (first run) or `npx supabase db reset` (clean re-apply). No manual SQL step is required for local dev.

### Using a cloud Supabase project instead

If you prefer to use a hosted Supabase project, add these variables to your `.env` and `.dev.vars` files:

| Variable       | Description                                                |
| -------------- | ---------------------------------------------------------- |
| `SUPABASE_URL` | Project URL from Supabase dashboard → Settings → API       |
| `SUPABASE_KEY` | `anon` public key from Supabase dashboard → Settings → API |

```
SUPABASE_URL=https://<project-ref>.supabase.co
SUPABASE_KEY=<anon-key>
```

A hosted project does not pick up the schema automatically. Apply the migrations once with `npx supabase link --project-ref <project-ref>` followed by `npx supabase db push`, and again whenever a new file lands in `supabase/migrations/`.

### Backing up the hosted project

The hosted (production) project has no Storage file backups from Supabase. Take an encrypted full backup (roles, schema, data, auth users, the `note-images` files) with `bash scripts/backup-prod.sh linked`, and restore it into a scratch stack to check it. Backups are written outside the repo (`~/backups/noteitdown` by default), encrypted with a gpg passphrase, and never committed. The full procedure is in [`docs/runbooks/backup-restore.md`](docs/runbooks/backup-restore.md).

### Email confirmation in local development

By default Supabase requires email confirmation before a user can sign in. To skip this during local development:

1. Open the Supabase dashboard for your project
2. Go to **Authentication → Email → Confirm email**
3. Toggle it **off**

Users can then sign in immediately after sign-up without clicking a confirmation link.

### Auth routes

| Route                                                           | Description                                              |
| --------------------------------------------------------------- | -------------------------------------------------------- |
| `/auth/signin`                                                  | Email/password sign-in form                              |
| `/auth/signup`                                                  | Email/password sign-up form                              |
| `/auth/confirm-email`                                           | Post-signup "check your inbox" page                      |
| `/campaigns/[campaignId]`                                       | A campaign's notes list (protected; 404 if not yours)    |
| `/campaigns/[campaignId]/notes/new`                             | Create-note form (protected; 404 if not yours)           |
| `/campaigns/[campaignId]/notes/[id]`                            | Read-only note detail page (protected; 404 if not yours) |
| `/campaigns/[campaignId]/map`                                   | The campaign's memory map (protected; 404 if not yours)  |
| `/campaigns/new`                                                | Create-campaign form (protected)                         |
| `/campaigns/[campaignId]/edit`                                  | Rename-campaign form (protected; 404 if not yours)       |
| `/dashboard`, `/campaigns`, `/map`, `/notes/new`, `/notes/[id]` | Redirects to the resolved-campaign URL above (protected) |

Route protection is handled in `src/middleware.ts`. Add paths to the `PROTECTED_ROUTES` array in `src/lib/protected-routes.ts` to require authentication; a route matches its exact path or the path followed by `/` (`/map` gates `/map/x`, not `/mapping`).

## Deployment

This project deploys to [Cloudflare Workers](https://workers.cloudflare.com/).

1. Build the project:

```bash
npm run build
```

2. Deploy with Wrangler:

```bash
npx wrangler deploy
```

Set `SUPABASE_URL` and `SUPABASE_KEY` as secrets in your Cloudflare dashboard or via `npx wrangler secret put`.

## Testing

Vitest runs two separate suites:

- **Unit** (`npm run test:unit`) — `src/**/*.test.ts`. No external services required; runs anywhere, including CI without Supabase.
- **Integration** (`npm run test:integration`) — `tests/integration/**/*.test.ts`. Exercises real service/DB calls against **local** Supabase only. Requires `npx supabase start` and `SUPABASE_URL` / `SUPABASE_KEY` in `.env` pointed at `127.0.0.1`/`localhost` — the suite refuses to run against anything else, and fails loudly (not silently) if Supabase isn't reachable.
- `npm test` runs both.

```bash
npx supabase start     # once, if not already running
npm run test:unit
npm run test:integration
```

## Smoke test

`scripts/smoke.mjs` is a dependency-free Node script that walks the whole auth flow (sign-up, sign-in, protected page, sign-out) over HTTP. Run it against the dev server or the production preview after dependency upgrades:

```bash
npm run dev            # or: npm run build && npm run preview
BASE_URL=http://localhost:4321 npm run smoke
```

It needs a reachable Supabase instance (local or cloud) with email confirmation disabled.

> **Note:** this script exists primarily to guard the development of the app — it is a fast sanity check that dependency upgrades did not break the build, the Cloudflare adapter or the Supabase auth flow. It is **not** a substitute for the Vitest suites above.

## CI

GitHub Actions runs two jobs on every push and PR to `main`:

- **ci** — lint, `astro check`, `npm run test:unit` and build. Configure `SUPABASE_URL` and `SUPABASE_KEY` as repository secrets for the build step.
- **smoke** — starts a local Supabase via the Supabase CLI, runs `npm run test:integration`, builds, serves the production preview on the Cloudflare runtime and runs `npm run smoke` against it. No secrets required.

## License

MIT

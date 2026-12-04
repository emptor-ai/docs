# OpenWrench Docs — CLAUDE.md

> Keep this file updated when navigation, languages, or the API surfaces change.

---

## Overview

Public Mintlify site for the **OpenWrench External API**: integration guides and generated API reference for the Buyer, Supplier, and Internal Teams (partners) surfaces. All documented endpoints live under `https://api.useopenwrench.com/api/external` (implemented in openwrench-app).

---

## Tech Stack

- Mintlify, configured by `docs.json` (`"theme": "mint"`). There is no `mint.json` and no `package.json`.
- Content is MDX; API reference pages are generated from OpenAPI 3.1 specs in `openapi/`.
- No CI workflows in the repo.

---

## Commands

From `README.md` (Mintlify starter kit):

```bash
npm i -g mintlify   # install the CLI
mintlify dev        # local preview, run from the repo root (where docs.json is)
mintlify install    # reinstall dependencies if `mintlify dev` won't start
```

The README still says to run from "where mint.json is"; in this repo that's `docs.json`.

---

## Directory Layout

```
docs.json               # site config: theme, colors, logo, navbar, navigation, redirects
buyer-api/              # Buyer API guides (English)
supplier-api/           # Supplier API guides (English)
partners-api/           # "Internal Teams API" guides (shown under the Buyer API tab)
openapi/
  buyer.json            # -> generated pages under buyer-reference/
  supplier.json         # -> supplier-reference/
  partners.json         # -> internal-teams-reference/
es/  fr-CA/  sv/        # translations, mirroring the English paths
fr/                     # stale: not referenced in docs.json, most files lack frontmatter
logo/  favicon.*        # branding
images/                 # starter-kit assets, not referenced by any page
```

---

## Navigation

- `docs.json` → `navigation.languages[]` with one entry each for `en`, `es`, `fr-CA`, `sv`. Each has two tabs (Buyer API, Supplier API) with groups: Getting Started, Guides, API Reference (an `openapi` group with `source` + `directory`), and, under Buyer, an Internal Teams API group with a nested `Endpoints` OpenAPI group.
- Page entries are paths without `.mdx` (e.g. `buyer-api/work-orders`, `es/buyer-api/work-orders`).
- Renamed or removed pages get an entry in `redirects` (`source` → `destination`).

### Adding a page

1. Create `<surface>/<slug>.mdx` with frontmatter (below).
2. Add `<surface>/<slug>` to the right group in the `en` language block of `docs.json`.
3. Add translated copies at `es/`, `fr-CA/`, `sv/` with the same slug, and add them to each language's block. Translate group/tab labels to match the existing ones in that language.
4. For endpoint changes, update the matching `openapi/*.json` spec; reference pages are generated from it.

---

## Page Conventions

Frontmatter used on every navigated page:

```yaml
---
title: "Buyer API authentication, rate limits, and pagination"
sidebarTitle: "Introduction"
description: "One-sentence summary of what the page covers."
icon: "building"   # optional; used on introduction pages
---
```

- Voice: second person ("you"), direct and task-oriented, addressed to integrators (facility operators, suppliers, internal service teams).
- `##` sections; code samples in fenced blocks (`bash` curl examples, `text` for URLs) using placeholders like `<your-key>` and `<shared-secret>`.
- Components in use: `<Card>`, `<CardGroup>`, `<Note>`, `<Warning>`.
- Link between pages with root-relative paths (e.g. `/supplier-api/wrenchmode`).
- Auth is two headers, `X-API-KEY` and `OW-KEY`; keys come from support@useopenwrench.com.
- When an English page changes, update the es, fr-CA, and sv versions in the same change (commit history shows separate "sync stale translations" fixes when this was missed).

---

## Deploy

Per the README, the Mintlify GitHub App deploys to production automatically on push to the default branch (`main`).

---

## What Claude Should NOT Do

- Don't commit directly to the default branch (`main`) — use feature branches and PRs. Merging to `main` publishes to production.
- Don't document unreleased or internal-only features, or expose internal endpoints, hosts, or admin routes. Only `/api/external` surfaces belong here.
- Don't put real API keys, shared secrets, tokens, or customer data in examples; use placeholders.
- Don't add or edit pages without updating `docs.json` navigation (and `redirects` when a path moves).
- Don't update only the English page when the change affects translated pages.
- Don't add new content to `fr/`; the live French locale is `fr-CA/`.
- Don't create MDX files under `*-reference/` paths; those pages are generated from `openapi/*.json`, so change the spec instead.

---

## Simplify Before Commit

Before every `git commit`, run the simplify skill on the changes and stage the fixes you keep; `.claude/hooks/simplify-gate.sh` blocks the commit until it has run on the current diff.

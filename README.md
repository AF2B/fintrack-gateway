# fintrack-gateway

The front door of the FinTrack platform: it finds out who is asking and sends
the request to the service that answers it. It keeps nothing.

## Run

```bash
make run   # http://127.0.0.1:8080
```

`make` lists every target; `make ci` is what the pipeline runs.

Locally it serves one person without a login, and answers only to `localhost` or
to an IP address. Anywhere else it stands behind a
login proxy (`IDENTITY_MODE=proxy`).

## Rules

- **Only the login proxy may reach the gateway**: it trusts the address in
  `X-Forwarded-Email`.
- A service learns the owner, a UUID derived from the address, and nothing else
  about the person. Cookies and tokens stop here.
- A request that changes something and comes from another site is refused.

## Paths

| Path | Service |
|---|---|
| `/months`, `/transactions`, `/categories`, `/installment-plans`, `/recurring`, `/archives` | [ledger](https://github.com/AF2B/fintrack-ledger) |
| `/goals`, `/budgets` | [goals](https://github.com/AF2B/fintrack-goals) |
| `/reports` | [reporting](https://github.com/AF2B/fintrack-reporting) |
| `/session` | who is signed in |
| `/backup` | everything the platform keeps about a person, in one file; a restore changes every service or none |

## Old backups

`PUT /backup` also reads the files of the two applications that kept everything
in the browser. Every row with an amount is kept:

- a row without an amount is a draft: it stays behind and is counted in the answer
- a repeated category name gets a number, and a deleted one comes back as removed
- an entry typed after its month was closed joins the closing
- a description above 200 characters continues in the note

A row that makes no sense refuses the whole file, and the answer names it.

## Versions

Tags are `v1`, `v2`, `v3`... The implementation before `v2` was written in OCaml
and lives on [GitLab](https://gitlab.com/andre.borbaaf2b/fintrack-gateway).

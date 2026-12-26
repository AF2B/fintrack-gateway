# fintrack-gateway

The front door of the FinTrack platform: it finds out who is asking and sends
the request to the service that answers it. It keeps nothing.

[![CI](https://github.com/AF2B/fintrack-gateway/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/AF2B/fintrack-gateway/actions/workflows/ci.yml)
[![Version](https://img.shields.io/github/v/tag/AF2B/fintrack-gateway?label=version)](https://github.com/AF2B/fintrack-gateway/tags)

- [Run](#run)
- [Architecture](#architecture)
- [Rules](#rules)
- [Paths](#paths)
- [Old backups](#old-backups)
- [Versions](#versions)

## Run

```bash
make run   # http://127.0.0.1:8080
```

`make` lists every target; `make ci` is what the pipeline runs.

Locally it serves one person without a login, and answers only to `localhost` or
to an IP address. Anywhere else it stands behind a
login proxy (`IDENTITY_MODE=proxy`).

## Architecture

An arrow means "imports". Nothing here has a database. The packages of support
(`httpserver`, `logging` and `telemetry`) are left out.

```mermaid
flowchart TD
  cmd["cmd<br/>settings and start"] --> httpapi["httpapi<br/>routes, proxy and answers"]
  cmd --> identity["identity<br/>who is asking"]
  cmd --> backup["backup<br/>joins and restores the parts"]
  httpapi --> identity
  httpapi --> backup
  httpapi --> legacy["legacy<br/>files of the old applications"]
  legacy --> backup
  legacy --> domain["fintrack-domain<br/>money and dates"]
```

What happens to each request:

```mermaid
flowchart TD
  request([Request]) --> id[Gets an X-Request-ID]
  id --> site{{"Does it change something<br/>from another site?"}}
  site -->|yes| cross(["403 cross_origin"])
  site -->|no| mode{{"IDENTITY_MODE"}}
  mode -->|single| host{{"localhost or<br/>an IP address?"}}
  host -->|no| unknown(["403 unknown_host"])
  host -->|yes| owner
  mode -->|proxy| email{{"Is there a valid<br/>X-Forwarded-Email?"}}
  email -->|no| nobody(["401 unauthenticated"])
  email -->|yes| family["The holder of the family,<br/>or the person"]
  family --> owner["Owner, a UUID<br/>cookies and address stop here"]
  owner --> path{{"Path"}}
  path -->|entries and months| ledger[ledger]
  path -->|goals and budgets| goals[goals]
  path -->|reports| reporting[reporting]
  path -->|fiscal coupons| coupons[coupons]
  path -->|session and backup| own[the gateway itself]
```

## Rules

- **Only the login proxy may reach the gateway**: it trusts the address in
  `X-Forwarded-Email`.
- A service learns the owner, a UUID derived from the address, and nothing else
  about the person. Cookies and tokens stop here.
- `FAMILIES` tells who shares the same data: one family per line, with the addresses
  separated by commas and the holder first. Everyone else sees the data of the holder
  in place of their own, which stays kept. Only who runs the platform decides it.
- A request that changes something and comes from another site is refused.

## Paths

| Path | Service |
|---|---|
| `/months`, `/transactions`, `/transfers`, `/accounts`, `/categories`, `/installment-plans`, `/recurring`, `/archives` | [ledger](https://github.com/AF2B/fintrack-ledger) |
| `/goals`, `/budgets` | [goals](https://github.com/AF2B/fintrack-goals) |
| `/reports` | [reporting](https://github.com/AF2B/fintrack-reporting) |
| `/coupons` | [coupons](https://github.com/AF2B/fintrack-coupons) |
| `/session` | who is signed in, and whether other people share the same data |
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

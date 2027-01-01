# fintrack-gateway

The front door of the FinTrack platform: it finds out who is asking and sends
the request to the service that answers it. It keeps nothing. Clojure, over the
[Borba framework](https://github.com/AF2B/be-boilerplate).

[![Quality](https://github.com/AF2B/fintrack-gateway/actions/workflows/quality.yml/badge.svg?branch=main)](https://github.com/AF2B/fintrack-gateway/actions/workflows/quality.yml)
[![Tests](https://github.com/AF2B/fintrack-gateway/actions/workflows/test.yml/badge.svg?branch=main)](https://github.com/AF2B/fintrack-gateway/actions/workflows/test.yml)
[![Documentation](https://github.com/AF2B/fintrack-gateway/actions/workflows/docs.yml/badge.svg?branch=main)](https://github.com/AF2B/fintrack-gateway/actions/workflows/docs.yml)
[![Security](https://github.com/AF2B/fintrack-gateway/actions/workflows/security.yml/badge.svg?branch=main)](https://github.com/AF2B/fintrack-gateway/actions/workflows/security.yml)
[![Version](https://img.shields.io/github/v/tag/AF2B/fintrack-gateway?label=version)](https://github.com/AF2B/fintrack-gateway/tags)

- [Run](#run)
- [Architecture](#architecture)
- [Rules](#rules)
- [Paths](#paths)
- [Old backups](#old-backups)
- [Development](#development)
- [Versions](#versions)

## Run

```bash
make run   # http://127.0.0.1:8080
```

`make` lists every target.

Locally it serves one person without a login, and answers only to `localhost` or
to an IP address. Anywhere else it stands behind a
login proxy (`IDENTITY_MODE=proxy`).

| Setting | What it is | Default |
|---|---|---|
| `IDENTITY_MODE` | `proxy` trusts the login proxy; `single` serves one person | `proxy` |
| `FAMILIES` | who shares the same data | nobody |
| `LEDGER_URL`, `GOALS_URL`, `REPORTING_URL`, `COUPONS_URL` | the services | `http://127.0.0.1:8081` to `:8084` |
| `LISTEN_ADDRESS` | where it answers | `:8080` |
| `ADMIN_ADDRESS` | where the metrics are | `127.0.0.1:9090` |
| `TIME_ZONE` | the zone that says which day is today | `America/Sao_Paulo` |
| `LOG_LEVEL` | `debug`, `info`, `warning` or `error` | `info` |

## Architecture

An arrow means "uses". Nothing here has a database. The routes and the settings are
data, in `config.edn`.

```mermaid
flowchart TD
  main["program<br/>command line"] --> config["config.edn<br/>paths and settings"]
  config --> forward["forward<br/>sends to a service"]
  config --> own["own<br/>session and backup"]
  forward --> door["door<br/>who may pass"]
  own --> door
  door --> person["person<br/>who is asking"]
  own --> backup["backup<br/>joins and restores the parts"]
  own --> legacy["legacy<br/>files of the old applications"]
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
- A request has at most 32 MB, and a backup 64 MB.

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

## Development

It needs Java 25, the [Clojure CLI](https://clojure.org/guides/install_clojure),
[babashka](https://babashka.org) and, for the security checks, Docker.

Run `make` to list the targets. `make ci` runs what the pipelines run.

| Pipeline | What it does |
|---|---|
| [Quality](.github/workflows/quality.yml) | format, lint, conventions and no reflection |
| [Tests](.github/workflows/test.yml) | every test |
| [Documentation](.github/workflows/docs.yml) | links |
| [Security](.github/workflows/security.yml) | secrets in the history and known vulnerabilities |

They are written once, in [`fintrack`](https://github.com/AF2B/fintrack/tree/main/.github/workflows).
The same repository builds the image and the final program, which has every service inside.

## Versions

Tags are `v1`, `v2`, `v3`... The [changelog](CHANGELOG.md) says what each one
brought. The implementation before `v2` was written in OCaml and lives on
[GitLab](https://gitlab.com/andre.borbaaf2b/fintrack-gateway); the one from `v2` to `v13`
was written in Go, and the one from `v14` to `v16` in Haskell.

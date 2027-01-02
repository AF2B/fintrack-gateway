# Changelog

What each version brought. The newest one comes first.

## v18 (2027-01-02)

- An answer keeps the media type that the service gave: in v17, every one was a file of an unknown type

## v17 (2027-01-01)

- The service is written in Clojure, over the Borba framework, with the same paths, rules and files of backup
- A path and a setting are data, in one file
- A file of an old application above 16 MB is refused: no browser kept that much, and it would take too much memory

## v16 (2026-12-31)

- A restore takes a third of the memory: a file of 55 MB used 790 MB, more than the gateway has in a cluster, and now uses 267 MB
- A backup is never delivered when the answer of a service was cut
- A file above the limit is always answered with its reason
- A program that cannot start tells the reason in one line

## v15 (2026-12-31)

- The platform can put the site in front of the gateway, inside of the same program

## v14 (2026-12-31)

- The front door is written in Haskell, with the same routes, the same owners and the same backups
- An old backup that already used the code of a category that is built in today keeps it, instead of being refused
- Settings only come from the environment: the YAML file of `--config` is gone
- Four pipelines check the format, the tests, the documentation and the security

## v13 (2026-12-26)

- Fiscal coupons

## v12 (2026-12-26)

- Fix how backups, old and large ones, are restored

## v11 (2026-12-25)

- A restore finishes or is undone

## v10 (2026-12-25)

- Families that share the same data

## v9 (2026-12-25)

- Open the accounts and the transfers

## v8 (2026-12-25)

- Accept the 22 built-in categories

## v7 (2026-12-25)

- Leave old drafts behind whatever they miss

## v6 (2026-12-25)

- Refuse unknown names in an installation without a login

## v5 (2026-12-25)

- Old backups with repeated budgets, and a short wait for lost services

## v4 (2026-12-25)

- Restore the backups of the old applications

## v3 (2026-12-25)

- Save and restore everything in one file

## v2 (2026-12-25)

- Serve each person only their own data

## v1 (2026-09-27)

- The implementation in OCaml, which lives on GitLab

# fintrack-gateway

The front door of the FinTrack platform: it finds out who is asking and sends
the request to the service that answers it. It keeps nothing.

## Run

```bash
make run   # http://127.0.0.1:8080
```

`make` lists every target; `make ci` is what the pipeline runs.

## Versions

Tags are `v1`, `v2`, `v3`... The implementation before `v2` was written in OCaml
and lives on [GitLab](https://gitlab.com/andre.borbaaf2b/fintrack-gateway).

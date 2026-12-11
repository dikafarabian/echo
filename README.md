# mirror-sync

One workflow that keeps every KSU and SuSFS mirror identical to its upstream.
Mirror list: `mirrors.json`. Schedule: every 12 hours, or run it by hand.
When one repo mirrors several upstreams, the extra ones live under a branch and tag prefix (susfs4ksu: `pershoot/`).

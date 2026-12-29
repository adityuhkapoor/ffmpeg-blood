# Contributor & Agent Workflow (`ffmpeg-blood`)

## Autonomy: Fix Gaps End-to-End
When you encounter a missing fast-path, probe field, bug, or parity gap in `ffmpeg-blood`, you are encouraged and authorized to fix it via **branch -> PR -> local tests -> self-merge -> atomic install**:

1. Check open PRs first (`gh pr list -R adityuhkapoor/ffmpeg-blood`) so you do not duplicate active work.
2. Branch from `origin/main` (`git fetch origin && git checkout -b <type>/<topic> origin/main`).
3. Implement the fix with regression tests in `tests.blood`.
4. Verify locally:
   ```sh
   blood test
   blood lint
   blood build --release --lto thin -o ./ffmpeg-blood
   ```
5. Open a PR, verify the diff is clean, and **self-merge once local tests pass** (`gh pr merge --squash --delete-branch`, or fast-forward merge to preserve a generic git author).
6. Install the built binary via **atomic rename** (never overwrite an active binary in place):
   ```sh
   cp ./ffmpeg-blood ~/.local/bin/ffmpeg-blood.tmp.$$ && mv -f ~/.local/bin/ffmpeg-blood.tmp.$$ ~/.local/bin/ffmpeg-blood
   ```

## Gap Ledger
Inspect recorded upstream fallbacks anytime with:
```sh
ffmpeg-blood --fallback-stats   # or --gaps, --json, --clear
```

## Public Repo OPSEC
This repository is **public**. Never commit personal names or personal emails, absolute local machine paths, credentials/secrets, or references to private repositories or private assets.

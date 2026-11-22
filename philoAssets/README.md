# PhiloAssets ops tooling

Ops tooling for the assets server. The stack itself (nginx-proxy-manager, nginx-static, FileBrowser) lives in the philoAssets repo.

- `root/`: the nightly backup of the asset files, deployed to the server (see its README).
- `smoke-test.py`: checks the live stack from outside, the way visitors and the portal see it, through Cloudflare and directly at the server's IP. It needs no secrets and changes nothing. The server-side counterpart is `check.sh` in the philoAssets repo.

## Smoke test

Use it around every change to the assets stack (upgrades, config, firewall, reboots): take a snapshot before, compare after. The comparison flags failed checks and anything that behaves differently from before. Snapshots land in `smoke-snapshots/` (gitignored); signed asset links expire after 24 hours, so take the "before" snapshot shortly before the change.

Usage, the checks and their expected results are in the script itself (`./smoke-test.py --help` and its check functions).

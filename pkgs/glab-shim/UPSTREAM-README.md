# glab shim

GitLab runs a mergeability check (UserMergeToRef on Gitaly) whenever an `unchecked` MR is read with
`GET projects/:id/merge_requests/:iid`. On project 86134161 that sheds load. The shim sits in front of the real
`glab` and answers those reads from the MR **list** endpoint, which returns the same fields without the check
(its own links say `with_merge_status_recheck=false`).

## What it rewrites

| Command | Answered from |
|---|---|
| `glab mr view <iid\|!iid\|MR URL\|branch\|none>` with optional `-R`, `-F/--output text\|json`, `--jq` | `merge_requests?iids[]=N&scope=all&state=all` (or `?source_branch=B&state=opened`) plus `merge_requests/N/pipelines?per_page=1` as `head_pipeline` and `pipeline` |
| `glab api [--hostname h] [-X GET] [-i/--include] projects/<p>/merge_requests/<iid>` | the same list call, the one element unwrapped. With `--include` (Hydra's form) the headers come back without the list's paging headers |

Everything else goes to the real glab unchanged via `exec`. That covers writes (merge, approve, note, update,
create), checkout, diff, `--web`, `-c`, `-s`, other flags, subpaths, `?query`, `-F/-f` fields and `--paginate`.
If the shim can't parse something, it passes it through. If no `jq` is found (`/usr/bin/jq` ships with macOS 15+),
everything passes through.

- `GLAB_SHIM_OFF=1` passes everything through.
- Each rewrite is logged to `~/Library/Logs/glab-shim.log` with its parent and grandparent command lines, so you
  can see who polls. The log rotates to `.log.1` at 1 MB.
- The real glab is the next `glab` on PATH that isn't the shim, falling back to `/opt/homebrew/bin` and
  `/usr/local/bin`. You can override it with `GLAB_SHIM_REAL`.

## Install (JumpCloud, as root)

Attach `glab` and `install.sh` to the command as files in one folder (for example `/tmp/glab-shim/`), then run
`/bin/bash /tmp/glab-shim/install.sh`. The installer:

- copies the shim to `/usr/local/redo/bin/glab` (root:wheel, 755), and never touches the real glab;
- adds a marked block that moves `/usr/local/redo/bin` to the front of PATH, to `/etc/zshenv`, `/etc/zshrc`,
  `/etc/zlogin` and `/etc/profile` (each file is created if missing);
- prints, for each user (UID 501 and up, not `_*`, Shared or Guest), which glab their login shell finds.

Running it again is safe: it replaces its own block and recopies the shim only if it changed.

**Why those files, and not `/etc/paths.d` or `/etc/zprofile`.**
- `/etc/paths.d` entries are added after `/etc/paths`, so `/usr/local/bin` and anything put there would still win.
- `/etc/zprofile` runs before `~/.zprofile`, where most people run `eval "$(brew shellenv)"`. That puts
  `/opt/homebrew/bin` back in front.
- `/etc/zlogin` runs last in a login shell, after `~/.zprofile` and `~/.zshrc`, so the shim ends up first.
- `/etc/zshrc` covers interactive shells that aren't login shells.
- `/etc/zshenv` covers `zsh -c` from agents and scripts.
- `/etc/profile` covers bash login shells.

On nix-darwin Macs, these files are links into the nix store. The installer edits the `.local` file that the link
sources (`/etc/zshenv.local` and so on) and never writes through the link.

Other flags:
- `--status` re-runs the per-user check.
- `--hydra-check` reports, per user, the Hydra version (the first `##` heading in its `CHANGELOG.md`) and whether
  Hydra's launchd service PATH includes the shim. It changes nothing.
- `--uninstall` removes the shim and every block, and deletes any file that held only the block.

## Verify

```sh
command -v glab                                  # /usr/local/redo/bin/glab
glab mr view 92293 -R redo/redoapp/product/redo -F json | jq '{iid,state,detailed_merge_status,head_pipeline}'
tail -3 ~/Library/Logs/glab-shim.log             # a rewrite=mr-view line
GLAB_SHIM_OFF=1 glab mr view 92293 -R redo/redoapp/product/redo   # the real glab
./test.sh                                        # fake-glab tests, under /bin/sh and /bin/bash
```

## Roll back

- Everywhere: `install.sh --uninstall` through JumpCloud.
- One person, right away: `export GLAB_SHIM_OFF=1`, or call `/opt/homebrew/bin/glab` directly.

## Known gaps

- **launchd services don't read shell files.** Hydra's service sets its own PATH
  (`<node dir>:/opt/homebrew/bin:...`), so its calls skip the shim. Hydra 0.106.1+ also pauses 86134161
  entirely. Any other LaunchAgent poller has the same gap.
- **Running sessions keep their old PATH.** Claude Code agent sessions run each command from a shell snapshot
  that does `export PATH=...`, taken when the session started. IDE terminals behave the same way. Sessions only get
  the shim once restarted after install.
- **Absolute paths are not covered.** Tools that run `/opt/homebrew/bin/glab` bypass the shim.
- **`~/.zshrc` with `brew shellenv` can still win** in interactive shells that aren't login shells (some IDE
  terminals, tmux), because `/etc/zshrc` runs before `~/.zshrc`. Bash users with `brew shellenv` in
  `~/.bash_profile` have the same problem. `--status` shows who isn't covered.
- **Calls that don't go through glab are not covered:** `curl` to the REST API, GitLab MCP
  `get_merge_request`, API clients inside other tools, and browser tabs on the MR page.
- **Not rewritten:** `glab mr diff/checkout/approve/merge/note <iid>` (glab GETs the MR first), the deprecated
  `/changes` endpoint, and `merge_requests/<iid>?include_diverged_commits_count=...`. They still trigger the check.
- **Statuses are never re-checked.** Because the check doesn't run, `detailed_merge_status` and `has_conflicts`
  can stay `unchecked` or go stale. A script that loops until the status leaves `unchecked`, or until it becomes
  `mergeable`, may wait forever or act on old data.
- **Some fields are missing from the list endpoint:** `diff_refs`, `changes_count`, `user`, `merge_error`,
  `rebase_in_progress`, `diverged_commits_count`, `first_contribution`. `head_pipeline` is the MR's newest
  pipeline, which can differ from the pipeline for its head SHA.
- **macOS updates can replace `/etc/zshrc` and `/etc/profile`.** Re-run the installer after an OS upgrade.

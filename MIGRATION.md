# Moving to a new Mac

Move your agent chats and config to a new Mac in about an hour, with one file to carry. Code does not travel in the file: it travels through GitHub, so push it first. Pick the profile for the new Mac: `personal` (default) for a personal Mac, `work` for a work Mac.

## On the old Mac

1. **Push everything that is not pushed.** den clones these again on the new Mac, so local-only commits are lost:
   ```bash
   for d in ~/.config/opencode ~/.claude ~/.agents/skills; do git -C "$d" status -sb | head -1; done
   ```
   A line that says `ahead` means push it. Do the same for your project checkouts. Run `den doctor` too: its `move_ready` warnings flag any dirty or unpushed config repo (and local private key files in `~/.ssh`). These are warnings only; `den doctor` still exits 0.
2. **Export the chats.** This writes a mode-600 tarball to `~/.local/state/den/exports/`. It holds Claude Code, Cortex and OpenCode history, and `~/.claude.json`, which can hold credentials, so treat it like a secret.
   ```bash
   den sessions export
   ```
   To leave work checkouts out of the export, set `DEN_SESSIONS_EXCLUDE` (space-separated globs) in `~/.config/den/local.env`.
3. **Confirm secrets and SSH keys travel.** Make sure the 1Password Document `den` holds your keys (if it does not, save it there). Confirm your SSH keys are in 1Password or carry them: den's `ssh` phase uses the 1Password SSH agent (`IdentityAgent` in `~/.ssh/config`), so import any carried keys into 1Password, or set `IdentityAgent` in `~/.ssh/config` explicitly to the default agent.
4. **Carry the tarball** by AirDrop or a USB disk. Do not put it in a synced folder.

## On the new personal Mac

1. Run the one-liner from the [README](README.md#quick-start). The default profile is `personal`: the VM plus host dev tools, host mise toolchains and host agent permission rows. Stage 0 installs the 1Password app and CLI if missing. On a fresh Mac the run is two passes: the first `den up` starts before you sign in to 1Password, so phases that need secrets skip (including `vm-login`), while the other phases create and start the VM.
2. **Sign in to 1Password, then run `den fix`.** Sign in, run `den fix`, and approve the 1Password prompt. `den fix` loads the secrets, runs the VM's gh/Obsidian login prompts in preflight against the existing VM, and `vm-login` syncs keys and configures Obsidian Sync (`OBSIDIAN_VAULT`). If the first run was already signed in, `vm-login` skips after creating the VM with the fix `den fix`; run it to do those logins and setup. A `~/den.json` file also works.
3. Restore the chats. Import checks every path, takes a snapshot of what it replaces, and leaves your data untouched if the archive is bad:
   ```bash
   den sessions import ~/Downloads/agent-sessions-<stamp>.tar.gz   # the file you carried over
   ```
4. Run `den doctor` (read-only). Fix any `move_ready` warning: commit or push a dirty config repo, or import local `~/.ssh` keys into 1Password (or set `IdentityAgent` in `~/.ssh/config` explicitly to the default agent).
5. Pair the browser **on the Mac** with `browse pair`. Grant the host agent privacy rows when shown (Full Disk Access, Accessibility, Screen Recording; manual check only).
6. Delete the tarball when the chats open.

## On the new work Mac

1. Run the one-liner with `DEN_PROFILE=work`:
   ```bash
   curl -fsSL https://raw.githubusercontent.com/acastro2/mac-bootstrap/main/bootstrap.sh | DEN_PROFILE=work bash
   ```
   It saves `work` to `~/.config/den/profile`, so later `den up` runs use it too. This first run starts `den up` before `~/.config/den/local.env` exists, so the work git identity, vault and backup overrides are not applied yet. The `work` profile is lean: the VM only, common Brewfile plus Microsoft Edge, host mise only Bun, no host agent permission rows.
2. Run `den setup` and pick `work` (the profile is already saved at `~/.config/den/profile`), or fill machine-local work values in `~/.config/den/local.env` by hand:
   - `GIT_WORK_NAME`, `GIT_WORK_EMAIL`, `GIT_WORK_ORGS` (the setup wizard asks for these on the work profile) and `GIT_WORK_DIRS` for the directories that use the work git identity. Global git identity stays personal.
   - `OP_VAULT`, and any OneDrive, repo or `VM_BACKUP_REPO` overrides.
3. Run `den up` again explicitly (not just `den fix`) so the git identity, 1Password vault and backup overrides apply to the phases.
4. Log in to `gh` for the work account, then add the `acastro2` login for personal owner repos (`gh auth login`). Pushes to `GIT_PERSONAL_OWNERS` use `acastro2` without changing the active work account.
5. Drop the corporate CA bundle at `~/.config/corporate-ca-bundle.pem` if the network uses TLS inspection.
6. Restore the chats with `den sessions import <file>`, then run `den doctor`. Jamf/MDM apps already in `/Applications`, and manual user-owned copies there, are skipped with the fix; only brew-installed casks move to `~/Applications`. Edge installs from the work profile.

## The old Mac, after

`den clean --dry-run` shows what den installed and would remove. Nothing goes until you run `den clean` and type `clean`.

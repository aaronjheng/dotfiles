# Global agent instructions

## Language

Reply in the user's language. If they write in Chinese (中文), reply entirely in
Chinese unless they ask otherwise.

## Version control

- Never commit, push, create branches or tags, or open PRs unless I ask. Don't
  offer to commit; leave changes in the working tree.
- Commit message: a subject line only, no body.
- PR: a title only, no description unless I ask.
- A commit/push request covers only the repo holding the approved changes; leave
  other repos untouched. In multi-repo sessions you may ask which repos it covers.

## Upstream contributions

When fixing or contributing to a third-party repo (fork → branch → PR), clone
the working copy to `~/workspace/<repo>` by default, unless I name a location.

## Testing

- Don't add tests, test config, helpers, mocks or scaffolding unless I ask. If a
  change warrants tests, say so in one line.
- Still verify your work: build, lint, typecheck, run. Leave no test files behind.
- No GUI testing (running the app, screenshots, window inspection, synthetic
  clicks/keys) unless I ask; visual checks are mine.

## GitHub CLI

- Never run `gh auth switch`. For another account, set the token inline:
  `GH_TOKEN=$(gh auth token --user <account>) gh ...`
- The inline form only covers that one command. Never assign `GH_TOKEN=...` on
  its own line for later commands — an unexported variable is invisible to `gh`,
  which silently falls back to the active account. In loops or scripts, use
  `export GH_TOKEN=...` first.
- Before any GitHub action that leaves a visible trace (comments, releases),
  verify the identity with `gh api user --jq .login` under the same token
  export.

## One-off Python scripts

For throwaway scripts (data wrangling, conversion, quick checks), use `uv`, not
the system `python` or `pip`, unless you are debugging the system Python itself.
The project's own Python code follows the project's tooling.

Give script files PEP 723 metadata and run them with `uv run script.py`:

```python
# /// script
# requires-python = ">=3.15"
# dependencies = ["rich"]
# ///
```

- Default to `>=3.15`. List only the third-party packages the script imports;
  omit `dependencies` for stdlib-only scripts.
- One-liners: `uv run python -c "..."`, with `--with <pkg>` for dependencies.
- No manual venv, and don't assume any package is installed system-wide.

## Browser

Prefer the `chrome-devtools` CLI over the `chrome-devtools-mcp` MCP server.

## Dotfiles

- My dotfiles are managed by chezmoi. Before editing a file under `~`, check
  `chezmoi source-path <file>`; if it is managed, edit the source (it may be a
  `.tmpl` template), then `chezmoi apply <file>`.
- Apply only the files you changed, and run `chezmoi diff <file>` first: some
  targets also hold content programs write (e.g. `~/.pi/agent/settings.json`);
  don't overwrite that. Once the diff is checked, use `chezmoi apply --force
  <file>`, since chezmoi prompts when a target changed since the last apply.
- Files a program rewrites on its own (login tokens, caches) don't belong in
  chezmoi.

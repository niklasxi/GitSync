# GitSync

Sync personal GitHub and GitLab repositories in both directions with one Bash script. GitSync discovers new projects and copies commits, branches, tags, profile READMEs, descriptions, published releases and supported assets.

```text
   GitHub                 GitSync                 GitLab
  ┌──────────┐           ┌──────────┐           ┌──────────┐
  │          │           │          │           │          │
  │  Repos   │ ◄───────► │ Compare  │ ◄───────► │  Repos   │
  │  Commits │ ◄───────► │  Detect  │ ◄───────► │  Commits │
  │  Tags    │ ◄───────► │   Sync   │ ◄───────► │  Tags    │
  │  Releases│ ◄───────► │          │ ◄───────► │  Releases│
  │          │           │          │           │          │
  └──────────┘           └────┬─────┘           └──────────┘
                              │
```

## Why I built GitSync

When GitHub suspended my account, I lost access to my repositories. GitHub never told me which repo or commit triggered the suspension. I built GitSync so I could keep a copy of my work on GitLab and keep coding if it ever happens again.

## Quick start

Requires Bash 3.2+, Git, jq 1.6+, curl 7.55+ and shasum. Create a [GitHub token](https://github.com/settings/tokens) and a [GitLab token](https://gitlab.com/-/user_settings/personal_access_tokens) with access to the projects you want to sync. Run in Bash to preview changes.

```bash
read -rsp 'GitHub token > ' GITHUB_TOKEN; echo
read -rsp 'GitLab token > ' GITLAB_TOKEN; echo
export GITHUB_TOKEN GITLAB_TOKEN
./gitsync.sh
```

Check matching names, collaborator access and CI settings before writing. Pushes can trigger workflows.

```bash
./gitsync.sh --only my-project --apply  # Sync one project
./gitsync.sh --apply                    # Sync both accounts once
./gitsync.sh --apply --interval 900     # Repeat every 15 minutes
```

Keep `.sync/` private. It contains Git history and sync state. GitSync reports conflicts and skips deletions, so removed items may return. Git LFS objects and external download links are excluded.

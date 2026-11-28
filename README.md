# zenodo-archive

A monthly backup of the public repositories of [github.com/R4-Laboratories](https://github.com/R4-Laboratories) to [Zenodo](https://zenodo.org). Each run adds a new version to one Zenodo record, titled `R4-Laboratories GitHub archive`.

## What it archives

- Every public repository that is not a fork, plus forks whose parent belongs to `UOR-Foundation`, `R4-Laboratories` or `Casey-allard`. Private repositories are never read: the list asks GitHub for public repositories only, and every clone runs anonymously with no token.
- For each repository:
  - `<repo>.bundle` holds all refs and history (`git bundle create --all` from a mirror clone). An empty repository gets no bundle.
  - `<repo>.lfs.tar` holds the Git LFS objects, only for repositories that use LFS. Objects GitHub no longer has are skipped with a warning.
  - `<repo>.releases.tar` holds every release's JSON and assets, for repositories that have releases.
- `github-metadata.tar.gz` holds the issues, pull requests, comments, review comments, releases, labels and milestones of every archived repository, as JSON from the GitHub API.
- `manifest.json` lists every file with its kind, repository, content key, size and SHA-256, and lists every repository.

A file is uploaded again only when its content changed. A bundle's key is the SHA-256 of the sorted `git ls-remote` output; a releases tar's key is the SHA-256 of its release and asset ids, names, sizes and update times. Files of repositories deleted from GitHub stay in the record and are marked `"repo_gone": true`. If nothing changed, the run deletes its unpublished draft and publishes nothing. A record holds about 100 files at most, so the script stops before calling Zenodo if a run would need more than 95 (use `EXCLUDE`).

Settings (environment variables of `scripts/archive.sh`): `ORG`, `OWN_OWNERS`, `EXCLUDE`, `ONLY`, `INCLUDE_RELEASES`, `INCLUDE_METADATA`, `ZENODO_API`, `ZENODO_TITLE`, `ZENODO_ACCESS` (default `open`), `ZENODO_LICENSE` (default `mit`), `PUBLISH`, `ARCHIVE_DRY_RUN`, `PREVIOUS_MANIFEST`, `OUT`, `LIST_ONLY`.

## One-time setup

1. Create a token on both https://sandbox.zenodo.org and https://zenodo.org (they are separate accounts): sign in, open **Applications**, then **Personal access tokens**, then **New token**, and tick the scopes `deposit:write` and `deposit:actions`.
2. Store the tokens as repository secrets. Each command prompts for the value:

   ```sh
   gh secret set ZENODO_SANDBOX_TOKEN --repo R4-Laboratories/zenodo-archive
   gh secret set ZENODO_TOKEN --repo R4-Laboratories/zenodo-archive
   ```

3. Test on the sandbox. Run the workflow by hand with target `sandbox` and publish off:

   ```sh
   gh workflow run zenodo-archive.yml --repo R4-Laboratories/zenodo-archive -f target=sandbox -f publish=false
   ```

   The log ends with the draft's URL. Open it on sandbox.zenodo.org and check the files and the description. Then run it again with `-f publish=true` and check the published sandbox record.
4. Go live:

   ```sh
   gh variable set ZENODO_SCHEDULE --body true --repo R4-Laboratories/zenodo-archive
   gh workflow run zenodo-archive.yml --repo R4-Laboratories/zenodo-archive -f target=zenodo -f publish=true
   ```

   From then on the workflow runs at 04:17 UTC on the 1st of each month and publishes to zenodo.org.

**Warning:** a published Zenodo record is public and permanent. Zenodo gives it a DOI, and its files cannot be deleted or replaced afterwards; a later run only adds a new version. Check the sandbox record before going live.

## Testing locally

No Zenodo token is needed for a dry run. It builds the files in `OUT` and prints the plan:

```sh
ORG=R4-Laboratories ONLY="ooo" ARCHIVE_DRY_RUN=1 OUT=./out bash scripts/archive.sh
LIST_ONLY=1 bash scripts/archive.sh          # which repositories would be archived
```

Pass `PREVIOUS_MANIFEST=./out/manifest.json` to a second dry run to see which files would be kept. On macOS, `tar` is not GNU tar, so the tars are not byte-identical, but change detection does not depend on them: the bundles are keyed by their refs and the metadata by its normalized JSON content.

## Limits and caveats

- A repository that later becomes private or is added to `EXCLUDE` keeps its last bundle in every new version, marked `repo_gone` in the manifest. Earlier versions are permanent anyway. Anyone who needs such data removed must contact Zenodo.
- About 95 files is the limit of one record. `EXCLUDE` keeps the count down.
- Test on the sandbox by running the workflow twice with no changes in between. The second run must leave no draft and no new version.
- Test recovery on the sandbox once a version is published: start a run, cancel it after the first `upload` line in its log, then run it again. Zenodo keeps one new-version draft per record, so the second run must reuse the cancelled run's draft and finish. If it fails instead, delete the leftover draft at sandbox.zenodo.org under **Upload** before the next run.

## Restore

Download the files from the Zenodo record.

- **Repository:** `git clone <repo>.bundle <repo>` restores the history. To recreate the repository elsewhere:

  ```sh
  git clone --mirror <repo>.bundle <repo>.git
  git -C <repo>.git push --mirror https://github.com/<new-owner>/<repo>.git
  ```

- **LFS objects:** unpack the tar into the mirror. It contains `lfs/objects/...`, so it lands in `<repo>.git/lfs/objects`. Then push the objects:

  ```sh
  tar -xf <repo>.lfs.tar -C <repo>.git
  git -C <repo>.git lfs push --all origin
  ```

- **Releases:** `<repo>.releases.tar` contains `releases/<tag>/release.json` (the GitHub API record) and `releases/<tag>/<asset>` for each asset. A `/` in a tag name becomes `_`. Recreate a release with `gh release create <tag> releases/<tag>/* --notes-file ...`, taking the notes from `release.json`.
- **Issues and pull requests:** `github-metadata.tar.gz` contains `github-metadata/<repo>/<endpoint>.json` for `issues`, `pulls`, `issues-comments`, `pulls-comments`, `releases`, `labels` and `milestones`. It is a record to read, not an import format.

## License

The script is MIT-licensed (see `LICENSE`). Each archived repository stays under its own license.

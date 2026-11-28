#!/usr/bin/env bash
# Back up the public repositories of a GitHub organization to one Zenodo record
# (one new version per run). See README.md for setup, testing and restore.
set -euo pipefail

ORG=${ORG:-R4-Laboratories}
OWN_OWNERS=${OWN_OWNERS:-UOR-Foundation R4-Laboratories Casey-allard}
EXCLUDE=${EXCLUDE:-}
ONLY=${ONLY:-}
INCLUDE_RELEASES=${INCLUDE_RELEASES:-true}
INCLUDE_METADATA=${INCLUDE_METADATA:-true}
ZENODO_API=${ZENODO_API:-https://sandbox.zenodo.org/api}
ZENODO_TITLE=${ZENODO_TITLE:-R4-Laboratories GitHub archive}
ZENODO_ACCESS=${ZENODO_ACCESS:-open}
ZENODO_LICENSE=${ZENODO_LICENSE:-mit}
PUBLISH=${PUBLISH:-false}
DRY=${ARCHIVE_DRY_RUN:-0}
LIST_ONLY=${LIST_ONLY:-0}
OUT=${OUT:-./out}
MAX_FILES=95

die() { echo "error: $*" >&2; exit 1; }
log() { echo "==> $*" >&2; }
for t in git git-lfs curl jq tar gzip gh; do command -v "$t" >/dev/null || die "missing tool: $t"; done
if command -v sha256sum >/dev/null; then sha() { sha256sum | cut -d' ' -f1; }; else sha() { shasum -a 256 | cut -d' ' -f1; }; fi
fsize() { wc -c <"$1" | tr -d ' '; }
inlist() { case " $2 " in *" $1 "*) return 0 ;; esac; return 1; }

# Git runs anonymously: no credential helper, no prompt, no tokens in its environment.
gitanon() { env -u GH_TOKEN -u GITHUB_TOKEN -u ZENODO_TOKEN GIT_TERMINAL_PROMPT=0 git -c credential.helper= "$@"; }
# GitHub API (public data; GH_TOKEN only raises the rate limit).
ghapi() { env -u ZENODO_TOKEN gh api -H 'Accept: application/vnd.github+json' "$@"; }
ghlist() { ghapi --paginate --slurp "$1" | jq 'add // []'; }

if tar --version 2>/dev/null | grep -q 'GNU tar'; then
  dtar() { tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner --format=gnu -cf "$1" -C "$2" "$3"; }
else
  log "tar is not GNU tar: archives will not be byte-deterministic (fine for local tests; CI uses GNU tar)"
  dtar() { tar -cf "$1" -C "$2" "$3"; }
fi

# ---------- select repositories ----------
log "listing public repositories of $ORG"
selected=()
forkparent=()
while IFS=$'\t' read -r name fork; do
  [ -n "$name" ] || continue
  if [ -n "$ONLY" ] && ! inlist "$name" "$ONLY"; then continue; fi
  if inlist "$name" "$EXCLUDE"; then continue; fi
  parent=""
  if [ "$fork" = true ]; then
    read -r powner parent < <(ghapi "repos/$ORG/$name" --jq '(.parent.owner.login // "") + " " + (.parent.full_name // "")')
    inlist "${powner:-}" "$OWN_OWNERS" || { log "skip fork $name (parent ${parent:-unknown})"; continue; }
  fi
  selected+=("$name"); forkparent+=("$parent")
done < <(ghlist "orgs/$ORG/repos?type=public&per_page=100" | jq -r '.[] | select(.private == false) | [.name, (.fork | tostring)] | @tsv')

if [ "$LIST_ONLY" = 1 ]; then printf '%s\n' "${selected[@]}"; exit 0; fi
[ "${#selected[@]}" -gt 0 ] || die "no repositories selected"

mkdir -p "$OUT"; OUT=$(cd "$OUT" && pwd)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/zenodo-archive.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
TODAY=$(date -u +%Y-%m-%d)
TOOL_COMMIT=${GITHUB_SHA:-$(git -C "$(dirname "$0")/.." rev-parse HEAD 2>/dev/null || echo unknown)}

# ---------- Zenodo helpers (never print the token or raw bodies) ----------
zc() { # zc METHOD URL [curl args...] -> body on stdout
  local m=$1 u=$2 code; shift 2
  code=$(curl --fail-with-body -sS -o "$WORK/zbody" -w '%{http_code}' -X "$m" \
    -H @<(printf 'Authorization: Bearer %s\n' "$ZENODO_TOKEN") "$@" "$u") || {
    echo "Zenodo $m ${u%%\?*} failed (HTTP ${code:-?}): $(jq -r '.message // empty' "$WORK/zbody" 2>/dev/null | head -c 300)" >&2
    return 1; }
  cat "$WORK/zbody"
}
zjson() { local m=$1 u=$2; shift 2; zc "$m" "$u" -H 'Content-Type: application/json' "$@"; }

# ---------- previous version ----------
PREV="$WORK/prev.json"; echo '{"files":[],"repos":[]}' >"$PREV"
DRAFT=""; BUCKET=""; : >"$WORK/draft_files.tsv"
if [ "$DRY" = 1 ]; then
  [ -n "${PREVIOUS_MANIFEST:-}" ] && cp "$PREVIOUS_MANIFEST" "$PREV"
  log "dry run: no Zenodo calls; previous manifest: ${PREVIOUS_MANIFEST:-none}"
else
  [ -n "${ZENODO_TOKEN:-}" ] || die "ZENODO_TOKEN is not set"
  prev_id=$(zc GET "$ZENODO_API/deposit/depositions?status=published&sort=mostrecent&size=100&all_versions=true" |
    jq -r --arg t "$ZENODO_TITLE" '[.[] | select(.metadata.title == $t) | .id] | max // empty')
  if [ -n "$prev_id" ]; then
    log "previous version: deposition $prev_id"
    murl=$(zc GET "$ZENODO_API/deposit/depositions/$prev_id/files" | jq -r '.[] | select(.filename == "manifest.json") | .links.download' | head -1)
    [ -n "$murl" ] && zc GET "$murl" >"$PREV"
    jq -e '.files' "$PREV" >/dev/null || die "previous manifest.json is unreadable"
  fi
fi
prevkey() { jq -r --arg f "$1" '.files[] | select(.file == $f) | .key' "$PREV" | head -1; }
draft_has() { if [ "$DRY" = 1 ]; then [ -n "$(prevkey "$1")" ]; else cut -f1 "$WORK/draft_files.tsv" | grep -qxF "$1"; fi; }

# ---------- plan: keys without cloning ----------
log "computing content keys for ${#selected[@]} repositories"
mkdir -p "$WORK/keys" "$WORK/api"
planned=0
for i in "${!selected[@]}"; do
  n=${selected[$i]}
  gitanon ls-remote "https://github.com/$ORG/$n.git" | LC_ALL=C sort >"$WORK/keys/$n.refs"
  if [ -s "$WORK/keys/$n.refs" ]; then
    sha <"$WORK/keys/$n.refs" >"$WORK/keys/$n.key"; planned=$((planned + 1))
    [ -n "$(prevkey "$n.lfs.tar")" ] && planned=$((planned + 1))
  else : >"$WORK/keys/$n.key"; fi
  mkdir -p "$WORK/api/$n"
  if [ "$INCLUDE_RELEASES" = true ] || [ "$INCLUDE_METADATA" = true ]; then
    ghlist "repos/$ORG/$n/releases?per_page=100" >"$WORK/api/$n/releases.json"
  fi
  if [ "$INCLUDE_RELEASES" = true ] && [ "$(jq length "$WORK/api/$n/releases.json")" -gt 0 ]; then
    jq -c '[.[] | {id, tag_name, assets: [.assets[] | {id, name, size, updated_at}] | sort_by(.id)}] | sort_by(.id)' \
      "$WORK/api/$n/releases.json" | sha >"$WORK/keys/$n.relkey"
    planned=$((planned + 1))
  fi
done
# Files of repos (or kinds) no longer produced are kept: it is a backup.
current=" ${selected[*]} "
jq -c '.files[] | select(.kind != "manifest" and .kind != "metadata")' "$PREV" >"$WORK/prevfiles.jsonl"
carried=0
while read -r e; do
  f=$(jq -r .file <<<"$e"); r=$(jq -r .repo <<<"$e")
  case "$f" in "$r.bundle") [ -s "$WORK/keys/$r.key" ] && inlist "$r" "$current" && continue ;; esac
  case "$f" in "$r.lfs.tar") [ -s "$WORK/keys/$r.key" ] && inlist "$r" "$current" && continue ;; esac
  case "$f" in "$r.releases.tar") [ -s "$WORK/keys/$r.relkey" ] && inlist "$r" "$current" && continue ;; esac
  carried=$((carried + 1))
done <"$WORK/prevfiles.jsonl"
total=$((planned + carried + 1)); [ "$INCLUDE_METADATA" = true ] && total=$((total + 1))
[ "$total" -le "$MAX_FILES" ] || die "planned $total files (> $MAX_FILES); Zenodo allows about 100 per record. Use EXCLUDE or split the archive."
log "planned files: $total (including $carried kept from repositories no longer listed)"

# ---------- open the draft ----------
if [ "$DRY" != 1 ]; then
  if [ -n "${prev_id:-}" ]; then
    draft_url=$(zc POST "$ZENODO_API/deposit/depositions/$prev_id/actions/newversion" | jq -r '.links.latest_draft')
  else
    draft_url=$(zjson POST "$ZENODO_API/deposit/depositions" -d '{}' | jq -r '.links.self')
  fi
  zc GET "$draft_url" >"$WORK/draft.json"
  DRAFT=$(jq -r .id "$WORK/draft.json"); BUCKET=$(jq -r .links.bucket "$WORK/draft.json")
  jq -r '.files[]? | [.filename, .id] | @tsv' "$WORK/draft.json" >"$WORK/draft_files.tsv"
  log "draft deposition $DRAFT"
fi

: >"$WORK/entries.jsonl"; : >"$WORK/repos.jsonl"
changed=0; count=0
printf '%-7s %-9s %-44s %s\n' ACTION KIND FILE KEY
entry() { # entry file kind repo key bytes sha256 [gone]
  jq -nc --arg file "$1" --arg kind "$2" --arg repo "$3" --arg key "$4" --argjson bytes "$5" --arg sha "$6" --arg gone "${7:-}" \
    '{file:$file, kind:$kind, repo:$repo, key:$key, bytes:$bytes, sha256:$sha} + (if $gone == "" then {} else {repo_gone:true} end)' >>"$WORK/entries.jsonl"
  count=$((count + 1))
  [ "$count" -le "$MAX_FILES" ] || die "file count passed $MAX_FILES while building; draft $DRAFT left unpublished"
}
keep() { # keep file kind repo key
  local b s; b=$(jq -r --arg f "$1" '[.files[] | select(.file == $f) | .bytes][0] // 0' "$PREV")
  s=$(jq -r --arg f "$1" '[.files[] | select(.file == $f) | .sha256][0] // ""' "$PREV")
  printf '%-7s %-9s %-44s %s\n' keep "$2" "$1" "$4"; entry "$1" "$2" "$3" "$4" "$b" "$s"
}
upload() { # upload path kind repo key  (path basename is the Zenodo filename)
  local p=$1 f; f=$(basename "$1")
  local b s; b=$(fsize "$p"); s=$(sha <"$p")
  printf '%-7s %-9s %-44s %s\n' upload "$2" "$f" "$4"
  if [ "$DRY" != 1 ]; then
    local fid; fid=$(awk -F'\t' -v f="$f" '$1 == f {print $2; exit}' "$WORK/draft_files.tsv")
    [ -n "$fid" ] && zc DELETE "$ZENODO_API/deposit/depositions/$DRAFT/files/$fid" >/dev/null
    zc PUT "$BUCKET/$f" --retry 3 --upload-file "$p" >/dev/null
    rm -f "$p"
  fi
  entry "$f" "$2" "$3" "$4" "$b" "$s"
}
unchanged() { [ "$(prevkey "$1")" = "$2" ] && draft_has "$1"; }

# ---------- per repository: build -> upload -> delete ----------
for i in "${!selected[@]}"; do
  n=${selected[$i]}; key=$(cat "$WORK/keys/$n.key")
  jq -nc --arg name "$n" --arg p "${forkparent[$i]}" --arg k "$key" \
    '{name:$name, fork_parent:(if $p == "" then null else $p end), empty:($k == ""), refs_key:(if $k == "" then null else $k end)}' >>"$WORK/repos.jsonl"
  if [ -n "$key" ]; then
    lfs_prev=$(prevkey "$n.lfs.tar")
    if unchanged "$n.bundle" "$key" && { [ -z "$lfs_prev" ] || unchanged "$n.lfs.tar" "$key"; }; then
      keep "$n.bundle" bundle "$n" "$key"
      [ -n "$lfs_prev" ] && keep "$n.lfs.tar" lfs "$n" "$key"
    else
      changed=1; m="$WORK/$n.git"
      gitanon clone -q --mirror "https://github.com/$ORG/$n.git" "$m"
      gitanon -C "$m" bundle create -q "$OUT/$n.bundle" --all
      upload "$OUT/$n.bundle" bundle "$n" "$key"
      if [ -n "$(gitanon -C "$m" lfs ls-files --all 2>/dev/null)" ]; then
        # Objects missing on the server (e.g. after a repo move) must not stop the backup.
        gitanon -C "$m" lfs fetch --all >/dev/null 2>&1 ||
          log "warning: $n: some Git LFS objects are missing on GitHub; archiving the ones that exist"
        if [ -d "$m/lfs/objects" ]; then
          dtar "$OUT/$n.lfs.tar" "$m" lfs/objects
          upload "$OUT/$n.lfs.tar" lfs "$n" "$key"
        fi
      fi
      rm -rf "$m"
    fi
  fi
  if [ -s "$WORK/keys/$n.relkey" ]; then
    rk=$(cat "$WORK/keys/$n.relkey")
    if unchanged "$n.releases.tar" "$rk"; then keep "$n.releases.tar" releases "$n" "$rk"; else
      changed=1; r="$WORK/rel/$n"; mkdir -p "$r/releases"
      while read -r rel; do
        tag=$(jq -r .tag_name <<<"$rel"); d="$r/releases/${tag//\//_}"; mkdir -p "$d"
        jq . <<<"$rel" >"$d/release.json"
        while IFS=$'\t' read -r an au; do
          [ -n "$an" ] && curl --fail -sSL --retry 3 -o "$d/$an" "$au"
        done < <(jq -r '.assets[] | [.name, .browser_download_url] | @tsv' <<<"$rel")
      done < <(jq -c '.[]' "$WORK/api/$n/releases.json")
      dtar "$OUT/$n.releases.tar" "$r" releases; rm -rf "$r"
      upload "$OUT/$n.releases.tar" releases "$n" "$rk"
    fi
  fi
done

# carry forward files of repos that disappeared (or kinds no longer produced)
while read -r e; do
  f=$(jq -r .file <<<"$e"); r=$(jq -r .repo <<<"$e")
  grep -qF "\"file\":\"$f\"" "$WORK/entries.jsonl" && continue
  draft_has "$f" || { log "warning: $f is in the previous manifest but not in the draft; dropped"; continue; }
  printf '%-7s %-9s %-44s %s\n' keep "$(jq -r .kind <<<"$e")" "$f" "(repo gone)"
  inlist "$r" "$current" && g="" || g=1
  jq -c --arg g "$g" 'if $g == "1" then . + {repo_gone:true} else . end' <<<"$e" >>"$WORK/entries.jsonl"; count=$((count + 1))
done <"$WORK/prevfiles.jsonl"

# ---------- GitHub metadata ----------
if [ "$INCLUDE_METADATA" = true ]; then
  md="$WORK/meta/github-metadata"
  for n in "${selected[@]}"; do
    mkdir -p "$md/$n"; cp "$WORK/api/$n/releases.json" "$md/$n/releases.json"
    for ep in "issues?state=all" "pulls?state=all" "issues/comments" "pulls/comments" "labels" "milestones?state=all"; do
      base=${ep%%\?*}; q=${ep#"$base"}; q=${q#\?}
      ghlist "repos/$ORG/$n/$base?per_page=100${q:+&$q}" >"$md/$n/${base//\//-}.json"
    done
  done
  dtar "$WORK/meta.tar" "$WORK/meta" github-metadata
  gzip -n -9 -c "$WORK/meta.tar" >"$OUT/github-metadata.tar.gz"
  mk=$(sha <"$OUT/github-metadata.tar.gz")
  if unchanged github-metadata.tar.gz "$mk"; then keep github-metadata.tar.gz metadata "" "$mk"; rm -f "$OUT/github-metadata.tar.gz"
  else changed=1; upload "$OUT/github-metadata.tar.gz" metadata "" "$mk"; fi
fi

if [ "$changed" = 0 ] && [ -n "$(jq -r '.files[0].file // empty' "$PREV")" ]; then
  if [ "$DRY" = 1 ]; then echo "no changes: a real run would discard the draft"; exit 0; fi
  zc POST "$ZENODO_API/deposit/depositions/$DRAFT/actions/discard" >/dev/null
  echo "no changes since the previous version; draft discarded, nothing published"; exit 0
fi

# ---------- manifest (always uploaded last) ----------
jq -n --arg g "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg org "$ORG" --arg tc "$TOOL_COMMIT" \
  --slurpfile files "$WORK/entries.jsonl" --slurpfile repos "$WORK/repos.jsonl" \
  '{generated_at:$g, org:$org, tool_commit:$tc, files:$files, repos:$repos}' >"$OUT/manifest.json"
mbytes=$(fsize "$OUT/manifest.json"); msha=$(sha <"$OUT/manifest.json")
printf '%-7s %-9s %-44s %s\n' upload manifest manifest.json "$msha"
if [ "$DRY" = 1 ]; then log "dry run complete; files in $OUT ($mbytes-byte manifest)"; exit 0; fi
fid=$(awk -F'\t' '$1 == "manifest.json" {print $2; exit}' "$WORK/draft_files.tsv")
[ -n "$fid" ] && zc DELETE "$ZENODO_API/deposit/depositions/$DRAFT/files/$fid" >/dev/null
zc PUT "$BUCKET/manifest.json" --retry 3 --upload-file "$OUT/manifest.json" >/dev/null

# ---------- metadata and publish ----------
list=$(jq -r '"<li>" + .name + (if .empty then " (empty)" else "" end) + "</li>"' "$WORK/repos.jsonl" | tr -d '\n')
desc="<p>Automated archive of the public repositories of <a href=\"https://github.com/$ORG\">github.com/$ORG</a>.</p><p>Each <code>.bundle</code> file restores with <code>git clone &lt;file&gt;</code>. Each repository's own license governs its contents; the license of this record covers only the archive packaging.</p><p>Archived repositories:</p><ul>$list</ul>"
jq -n --arg t "$ZENODO_TITLE" --arg v "$TODAY" --arg a "$ZENODO_ACCESS" --arg l "$ZENODO_LICENSE" --arg d "$desc" \
  '{metadata:{upload_type:"software", title:$t, version:$v, publication_date:$v, description:$d, access_right:$a, license:$l,
    creators:[{name:"Allard, Casey", affiliation:"R4 Laboratories"}]}}' >"$WORK/meta.json"
zjson PUT "$ZENODO_API/deposit/depositions/$DRAFT" --data @"$WORK/meta.json" >/dev/null
if [ "$PUBLISH" = true ]; then
  zc POST "$ZENODO_API/deposit/depositions/$DRAFT/actions/publish" | jq -r '"published: " + (.links.html // "") + " doi " + (.doi // "")'
else
  echo "draft left unpublished for inspection: $(jq -r '.links.html // empty' "$WORK/draft.json")"
fi

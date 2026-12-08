#!/usr/bin/env bash
# Run the KTH examiner prompt against a thesis PDF.
# -E makes the ERR trap fire inside functions too. Never call a function as
# the condition of if/while/!/||/&&: bash then suspends set -e for the whole
# function body and failures go unnoticed. .shellcheckrc enables SC2310 to
# catch that.
set -Eeuo pipefail

usage() {
  cat <<'EOF'
Usage: ./run-thesis.sh [--claude] [--model MODEL] [--package URL|DIR] THESIS.pdf

Runs prompt.md on THESIS.pdf using Codex by default, or Claude with --claude.
The complete machine-readable transcript, final evaluation, prompt copy, and
model/version metadata are saved in a run folder next to THESIS.pdf:
THESIS_DIR/<thesis>-<timestamp>-<engine>/.

--package gives the thesis's replication package, which prompt.md requires the
examiner to inspect. It is fetched into the run directory before the model
starts, because the model runs without network or write access. Accepted:
  https://github.com/OWNER/REPO[/...]              shallow git clone
  https://github.com/OWNER/REPO/releases/tag/TAG   clone at TAG + release assets (needs gh)
  https://zenodo.org/records/ID (or a 10.5281/zenodo.ID DOI)   all record files
  DIR                                              a local copy, used in place
ZIP assets are extracted next to the archive. Without --package the
evaluation is provisional and cannot be PASS.
EOF
}

engine=codex
model=
package=

while (($#)); do
  case "$1" in
    --claude) engine=claude; shift ;;
    --model)
      (($# >= 2)) || { echo "--model needs a value." >&2; exit 2; }
      model=$2
      shift 2
      ;;
    --package)
      (($# >= 2)) || { echo "--package needs a URL or directory." >&2; exit 2; }
      package=$2
      shift 2
      ;;
    --help|-h) usage; exit 0 ;;
    --*) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    *)
      [[ -z ${pdf:-} ]] || { echo "Pass exactly one PDF." >&2; exit 2; }
      pdf=$1
      shift
      ;;
  esac
done

[[ -n ${pdf:-} ]] || { usage >&2; exit 2; }
[[ -f $pdf ]] || { echo "PDF not found: $pdf" >&2; exit 2; }
[[ $pdf == *.pdf || $pdf == *.PDF ]] || { echo "Input must be a PDF: $pdf" >&2; exit 2; }

root=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
pdf_dir=$(cd "$(dirname "$pdf")" && pwd)
pdf=$pdf_dir/$(basename "$pdf")
prompt=$root/prompt.md
[[ -f $prompt ]] || { echo "Missing $prompt" >&2; exit 2; }

slug=$(basename "${pdf%.*}" | tr '[:upper:]' '[:lower:]' | tr -cs '[:alnum:]' '-')
slug=${slug#-}
slug=${slug%-}
stamp=$(date +%Y%m%d-%H%M%S)
# Each report lives in a subfolder of the thesis's own folder.
out=$pdf_dir/$slug-$stamp-$engine
suffix=1
while [[ -e $out ]]; do
  out=$pdf_dir/$slug-$stamp-$engine-$suffix
  ((suffix++))
done
mkdir -p "$out"
cp "$prompt" "$out/prompt.md"

# Extract every ZIP under $1 into a sibling directory named after the archive.
extract_zips() {
  local zip
  while IFS= read -r -d '' zip; do
    command -v unzip >/dev/null || { echo 'unzip is required to extract package archives.' >&2; return 1; }
    unzip -q -o "$zip" -d "${zip%.*}"
  done < <(find "$1" -type f -iname '*.zip' -print0)
}

# Fetch the replication package into $out/package. The contents are untrusted
# data: they are only downloaded and unpacked here, never executed.
fetch_package() {
  local src=$1 dest=$out/package owner repo tag id
  if [[ -d $src ]]; then
    package_dir=$(cd "$src" && pwd)
    return
  fi
  mkdir -p "$dest"
  package_dir=$dest
  if [[ $src =~ ^https?://github\.com/([^/]+)/([^/]+)/releases/tag/([^/?#]+) ]]; then
    owner=${BASH_REMATCH[1]} repo=${BASH_REMATCH[2]%.git} tag=${BASH_REMATCH[3]}
    GIT_TERMINAL_PROMPT=0 git -c advice.detachedHead=false clone -q --depth 1 --branch "$tag" \
      "https://github.com/$owner/$repo" "$dest/repo"
    command -v gh >/dev/null || { echo 'gh is required to download GitHub release assets.' >&2; return 1; }
    gh release download "$tag" -R "$owner/$repo" -D "$dest/release-assets"
  elif [[ $src =~ ^https?://github\.com/([^/]+)/([^/?#]+) ]]; then
    owner=${BASH_REMATCH[1]} repo=${BASH_REMATCH[2]%.git}
    GIT_TERMINAL_PROMPT=0 git clone -q --depth 1 "https://github.com/$owner/$repo" "$dest/repo"
  elif [[ $src =~ zenodo\.org/(records?|doi/10\.5281/zenodo\.)/?([0-9]+) || $src =~ 10\.5281/zenodo\.([0-9]+) ]]; then
    id=${BASH_REMATCH[-1]}
    command -v jq >/dev/null || { echo 'jq is required to list Zenodo files.' >&2; return 1; }
    mkdir -p "$dest/zenodo"
    curl -fsSL "https://zenodo.org/api/records/$id" > "$dest/zenodo-record.json"
    jq -r '.files[] | [.key, .links.self] | @tsv' "$dest/zenodo-record.json" > "$dest/zenodo-files.tsv"
    [[ -s $dest/zenodo-files.tsv ]] || { echo "Zenodo record $id lists no files." >&2; return 1; }
    while IFS=$'\t' read -r key link; do
      curl -fsSL -o "$dest/zenodo/${key//\//_}" "$link"
    done < "$dest/zenodo-files.tsv"
  else
    echo "Unsupported --package source: $src (expected a GitHub or Zenodo URL, or a directory)." >&2
    return 1
  fi
  extract_zips "$dest"
}

package_dir=
if [[ -n $package ]]; then
  # Any failing step exits the script (set -e); the trap reports it and
  # removes the run directory, since no model was called.
  trap 'echo "Could not fetch the replication package from $package." >&2; rm -rf "$out"' ERR
  fetch_package "$package"
  trap - ERR
else
  echo 'No --package given: the evaluation will be provisional and cannot be PASS (prompt.md, Verification).' >&2
fi

# Resolve Codex's configured default before starting, so the recorded model is
# specific even when the caller did not pass --model.
if [[ $engine == codex && -z $model && -f ${CODEX_HOME:-$HOME/.codex}/config.toml ]]; then
  model=$(sed -nE 's/^[[:space:]]*model[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "${CODEX_HOME:-$HOME/.codex}/config.toml" | head -n 1)
fi
# Codex's transcript does not name the model, so the run must know it upfront:
# the protocol requires the exact model in metadata.txt.
if [[ $engine == codex && -z $model ]]; then
  echo 'Cannot tell which model Codex would use: pass --model or set model in config.toml.' >&2
  rm -rf "$out"
  exit 2
fi

instructions=$(cat <<EOF
Evaluate the thesis PDF at "$pdf" using the examiner instructions in "$prompt".
Read the entire PDF, figures included; use local read-only tools such as pdftotext if needed.
$(if [[ -n $package_dir ]]; then
  printf 'The replication package (from %s) is at "%s"; inspect it as prompt.md'"'"'s Verification section requires. Do not try to download it again.' "$package" "$package_dir"
else
  printf 'No replication package was provided to this run: state in the Verdict that the evaluation is provisional, as prompt.md'"'"'s Verification section requires.'
fi)
Follow prompt.md's Output Format exactly. Cite page or section references when possible.
This is an evaluation task: do not modify any files and do not make commits.
Return only the completed evaluation in your final answer.
EOF
)

{
  printf 'engine=%s\n' "$engine"
  # model= is the model that actually ran; Claude's is read from the transcript
  # after the run, so for Claude it is written at the end.
  printf 'model_requested=%s\n' "${model:-CLI default}"
  if [[ $engine == codex ]]; then printf 'model=%s\n' "$model"; fi
  printf 'started_at=%s\n' "$(date --iso-8601=seconds)"
  printf 'pdf=%s\n' "$pdf"
  printf 'pdf_sha256=%s\n' "$(sha256sum "$pdf" | awk '{print $1}')"
  printf 'prompt_sha256=%s\n' "$(sha256sum "$prompt" | awk '{print $1}')"
  printf 'package=%s\n' "${package:-none}"
  if [[ -n $package_dir ]]; then printf 'package_dir=%s\n' "$package_dir"; fi
} > "$out/metadata.txt"

status=0
if [[ $engine == codex ]]; then
  command -v codex >/dev/null || { echo 'codex is not installed.' >&2; exit 127; }
  codex_args=(exec --json --color never --sandbox read-only -C "$root" --output-last-message "$out/evaluation.md")
  [[ -n $model ]] && codex_args+=(--model "$model")
  # stderr may carry wrapper noise; only the version line belongs here.
  printf 'cli_version=%s\n' "$(codex --version 2>/dev/null)" >> "$out/metadata.txt"
  # Do not stream JSONL to the terminal: tool output from a long PDF can be
  # very large. The file is the complete transcript for sharing or auditing.
  codex "${codex_args[@]}" "$instructions" > "$out/transcript.jsonl" 2>&1 || status=$?
else
  command -v claude >/dev/null || { echo 'claude is not installed.' >&2; exit 127; }
  claude_args=(-p --verbose --output-format stream-json --permission-mode dontAsk --add-dir "$pdf_dir")
  [[ -n $model ]] && claude_args+=(--model "$model")
  printf 'cli_version=%s\n' "$(claude --version 2>/dev/null)" >> "$out/metadata.txt"
  # --add-dir takes several values: "--" keeps it from swallowing the prompt.
  claude "${claude_args[@]}" -- "$instructions" > "$out/transcript.jsonl" 2>&1 || status=$?
  # Keep a convenient text copy of the final answer when Claude emits JSONL.
  # jq decodes the JSON string escapes, so real newlines land in the Markdown.
  command -v jq >/dev/null || { echo 'jq is required to extract the evaluation.' >&2; exit 127; }
  # fromjson? skips the non-JSON lines that stderr merges into the transcript;
  # picking the last result inside jq keeps the decoded newlines intact.
  jq -R -r -s '[splits("\n") | fromjson? | select(.type == "result") | .result // empty]
              | last // ""' "$out/transcript.jsonl" > "$out/evaluation.md"
  # The init event names the model the CLI resolved, aliases and defaults
  # included; models_used also lists any subagent models.
  run_model=$(jq -R -r -s '[splits("\n") | fromjson? | select(.type == "system" and .subtype == "init") | .model // empty]
                           | first // ""' "$out/transcript.jsonl")
  models_used=$(jq -R -r -s '[splits("\n") | fromjson? | select(.type == "assistant") | .message.model? // empty]
                             | unique | join(",")' "$out/transcript.jsonl")
  printf 'model=%s\n' "${run_model:-UNRESOLVED}" >> "$out/metadata.txt"
  printf 'models_used=%s\n' "$models_used" >> "$out/metadata.txt"
fi

printf 'finished_at=%s\n' "$(date --iso-8601=seconds)" >> "$out/metadata.txt"
printf 'exit_status=%s\n' "$status" >> "$out/metadata.txt"

# The engine's output goes to the transcript only, so surface the outcome here:
# the evaluation on success, the engine's own error messages on failure.
if ((status == 0)) && [[ -s $out/evaluation.md ]]; then
  cat "$out/evaluation.md"
  printf '\nSaved transcript and evaluation in %s\n' "$out"
  if [[ $engine == claude && -z $run_model ]]; then
    echo 'The transcript does not name the model that ran (model=UNRESOLVED): the protocol requires it. Re-run with --model.' >&2
    exit 3
  fi
  exit 0
fi

echo "$engine failed (exit status $status); no evaluation produced." >&2
errors=
if command -v jq >/dev/null; then
  # Codex reports turn.failed/error events; Claude reports an is_error result.
  errors=$(jq -R -r 'fromjson? | select(.type == "turn.failed" or (.type == "result" and .is_error == true))
                     | .error.message? // .result? // empty' "$out/transcript.jsonl" 2>/dev/null || true)
fi
if [[ -n $errors ]]; then
  printf '%s\n' "$errors" >&2
else
  echo "Last lines of the transcript:" >&2
  tail -n 20 "$out/transcript.jsonl" >&2
fi
printf 'Full transcript in %s\n' "$out/transcript.jsonl" >&2
((status != 0)) && exit "$status"
exit 1

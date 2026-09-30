#!/usr/bin/env bash
# Run the KTH examiner prompt against a thesis PDF.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ./run-thesis.sh [--claude] [--model MODEL] THESIS.pdf

Runs prompt.md on THESIS.pdf using Codex by default, or Claude with --claude.
The complete machine-readable transcript, final evaluation, prompt copy, and
model/version metadata are saved under runs/.
EOF
}

engine=codex
model=

while (($#)); do
  case "$1" in
    --claude) engine=claude; shift ;;
    --model)
      (($# >= 2)) || { echo "--model needs a value." >&2; exit 2; }
      model=$2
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
pdf=$(cd "$(dirname "$pdf")" && pwd)/$(basename "$pdf")
prompt=$root/prompt.md
[[ -f $prompt ]] || { echo "Missing $prompt" >&2; exit 2; }

slug=$(basename "${pdf%.*}" | tr '[:upper:]' '[:lower:]' | tr -cs '[:alnum:]' '-')
slug=${slug#-}
slug=${slug%-}
stamp=$(date +%Y%m%d-%H%M%S)
out=$root/runs/$slug-$stamp-$engine
suffix=1
while [[ -e $out ]]; do
  out=$root/runs/$slug-$stamp-$engine-$suffix
  ((suffix++))
done
mkdir -p "$out"
cp "$prompt" "$out/prompt.md"

# Resolve Codex's configured default before starting, so the recorded model is
# specific even when the caller did not pass --model.
if [[ $engine == codex && -z $model && -f ${CODEX_HOME:-$HOME/.codex}/config.toml ]]; then
  model=$(sed -nE 's/^[[:space:]]*model[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "${CODEX_HOME:-$HOME/.codex}/config.toml" | head -n 1)
fi

instructions=$(cat <<EOF
Evaluate the thesis PDF at "$pdf" using the examiner instructions in "$prompt".
Read the entire PDF; use local read-only tools such as pdftotext if needed.
Follow prompt.md's Output Format exactly. Cite page or section references when possible.
This is an evaluation task: do not modify any files and do not make commits.
Return only the completed evaluation in your final answer.
EOF
)

{
  printf 'engine=%s\n' "$engine"
  printf 'model=%s\n' "${model:-CLI default}"
  printf 'started_at=%s\n' "$(date --iso-8601=seconds)"
  printf 'pdf=%s\n' "$pdf"
  printf 'pdf_sha256=%s\n' "$(sha256sum "$pdf" | awk '{print $1}')"
  printf 'prompt_sha256=%s\n' "$(sha256sum "$prompt" | awk '{print $1}')"
} > "$out/metadata.txt"

status=0
if [[ $engine == codex ]]; then
  command -v codex >/dev/null || { echo 'codex is not installed.' >&2; exit 127; }
  codex_args=(exec --json --color never --sandbox read-only -C "$root" --output-last-message "$out/evaluation.md")
  [[ -n $model ]] && codex_args+=(--model "$model")
  codex --version >> "$out/metadata.txt" 2>&1
  # Do not stream JSONL to the terminal: tool output from a long PDF can be
  # very large. The file is the complete transcript for sharing or auditing.
  codex "${codex_args[@]}" "$instructions" > "$out/transcript.jsonl" 2>&1 || status=$?
else
  command -v claude >/dev/null || { echo 'claude is not installed.' >&2; exit 127; }
  claude_args=(-p --verbose --output-format stream-json --permission-mode dontAsk)
  [[ -n $model ]] && claude_args+=(--model "$model")
  claude --version >> "$out/metadata.txt" 2>&1
  claude "${claude_args[@]}" "$instructions" > "$out/transcript.jsonl" 2>&1 || status=$?
  # Keep a convenient text copy of the final answer when Claude emits JSONL.
  # jq decodes the JSON string escapes, so real newlines land in the Markdown.
  command -v jq >/dev/null || { echo 'jq is required to extract the evaluation.' >&2; exit 127; }
  # fromjson? skips the non-JSON lines that stderr merges into the transcript;
  # picking the last result inside jq keeps the decoded newlines intact.
  jq -R -r -s '[splits("\n") | fromjson? | select(.type == "result") | .result // empty]
              | last // ""' "$out/transcript.jsonl" > "$out/evaluation.md"
fi

printf 'finished_at=%s\n' "$(date --iso-8601=seconds)" >> "$out/metadata.txt"
printf 'exit_status=%s\n' "$status" >> "$out/metadata.txt"

# The engine's output goes to the transcript only, so surface the outcome here:
# the evaluation on success, the engine's own error messages on failure.
if ((status == 0)) && [[ -s $out/evaluation.md ]]; then
  cat "$out/evaluation.md"
  printf '\nSaved transcript and evaluation in %s\n' "$out"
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

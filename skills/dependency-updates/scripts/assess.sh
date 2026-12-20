#!/usr/bin/env bash
# Assess a dependency update's untrusted material with a read-only reader.
#
# Usage: assess.sh <material folder> [question file]
# The material folder must contain pr-comments.json, pr-reviews.json and
# pr-review-comments.json, each containing the complete paginated API response.
#
# The reader is a Claude session given only the Read, Grep and Glob tools, in
# restricted mode, inside the material folder: it can read the material and
# nothing else, and cannot write files, run commands or reach the network. Its
# instructions are assets/reader.md, and the question file, when given, is added
# to them. It prints what it found as JSON that matches assets/findings.schema.json.
#
# Environment:
#   ASSESS_MODEL  the reader's model (default: claude-sonnet-5-5)
# Exit: 0 assessed; 1 invalid discussion files or no assessment; 2 usage.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
material=${1:-}
question=${2:-}
if [[ -z $material || ! -d $material ]]; then
  echo "usage: assess.sh <material folder> [question file]" >&2
  exit 2
fi
if [[ -n $question && ! -f $question ]]; then
  echo "assess.sh: no such question file: $question" >&2
  exit 2
fi

for discussion_file in pr-comments.json pr-reviews.json pr-review-comments.json; do
  if [[ ! -s $material/$discussion_file ]] ||
     ! jq -e -s 'length == 1 and (.[0] | type == "array" and length > 0 and all(.[]; type == "array" and all(.[]; type == "object")))' \
       "$material/$discussion_file" >/dev/null; then
    echo "assess.sh: missing or invalid GitHub response in $discussion_file" >&2
    exit 1
  fi
done

prompt=$(cat "$here/assets/reader.md")
if [[ -n $question ]]; then
  prompt+=$'\n\n## The question\n\n'"$(cat "$question")"
fi

out=$(cd "$material" && claude -p \
  --model "${ASSESS_MODEL:-claude-sonnet-5-5}" \
  --restricted --strict-mcp-config \
  --tools "Read,Grep,Glob" \
  --permission-mode dontAsk \
  --output-format json \
  --json-schema "$(cat "$here/assets/findings.schema.json")" \
  "$prompt" </dev/null) || {
  echo "assess.sh: the reader exited with an error" >&2
  exit 1
}

jq -e '.is_error == false and (.structured_output | type == "object")' <<<"$out" >/dev/null || {
  echo "assess.sh: the reader returned no assessment" >&2
  exit 1
}
jq '.structured_output' <<<"$out"

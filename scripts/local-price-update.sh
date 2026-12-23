#!/usr/bin/env bash
# Run price verification for all tools locally.
# Four-phase pipeline: research → diff → validate → apply.
#
# Usage:
#   ./scripts/local-price-update.sh                          # all tools, sequential
#   ./scripts/local-price-update.sh cursor aider              # specific tools only
#   ./scripts/local-price-update.sh -j4                       # all tools, 4 parallel
#   ./scripts/local-price-update.sh --model claude-opus-5   # override model
#   ./scripts/local-price-update.sh --research-max-turns 18 cursor  # override research turns
#   ./scripts/local-price-update.sh --validate-max-turns 4         # override validation turns
set -euo pipefail

DATE=$(date -u +%Y-%m-%d)
PARALLEL=1
MODEL="claude-sonnet-5-6"
RESEARCH_MAX_TURNS=25
VALIDATE_MAX_TURNS=18
SLUGS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    -j[0-9]*)    PARALLEL="${1#-j}"; shift ;;
    -j)          PARALLEL="$2"; shift 2 ;;
    --model)     MODEL="$2"; shift 2 ;;
    --research-max-turns) RESEARCH_MAX_TURNS="$2"; shift 2 ;;
    --validate-max-turns) VALIDATE_MAX_TURNS="$2"; shift 2 ;;
    *)           SLUGS+=("$1"); shift ;;
  esac
done

if [[ ${#SLUGS[@]} -eq 0 ]]; then
  for f in data/tools/*.json; do
    SLUGS+=("$(basename "$f" .json)")
  done
fi

mkdir -p logs findings diff-results validated

# Clean working files for tools being processed (prevent stale data from previous runs)
for slug in "${SLUGS[@]}"; do
  rm -f "findings/${slug}.json" "diff-results/${slug}.json" "validated/${slug}.json"
done

echo "Price update $DATE — ${#SLUGS[@]} tools, parallelism: $PARALLEL, model: $MODEL, research-max-turns: $RESEARCH_MAX_TURNS, validate-max-turns: $VALIDATE_MAX_TURNS"
echo "Pipeline: research → diff → validate (conditional) → apply"
echo ""

run_pipeline() {
  local slug="$1"
  local logfile="logs/${slug}.log"
  echo "━━━ $slug ━━━"

  # Phase 1: Research (no Edit permission)
  echo "  [$slug] Phase 1: Research"
  ./scripts/fetch-render.sh "$slug"
  if claude -p "Today is $DATE. Tool: $slug. Read docs/price-update.md and execute. A verbatim render of vendor.pricing_url is at fetched/${slug}.md if present. Pages named with https:// in verification_override are rendered to fetched/${slug}__*.md (file name = page URL)." \
    --model "$MODEL" --max-turns "$RESEARCH_MAX_TURNS" \
    --allowedTools "Read,Write,Glob,Grep,WebSearch,WebFetch,Bash(jq *)" \
    --disallowedTools "Agent,Edit" \
    2>&1 | tee "$logfile"; then
    true
  else
    echo "  $slug: research FAILED (exit $?, see $logfile)"
    echo ""
    return
  fi

  # Safety: restore data file if agent wrote to it despite instructions
  git checkout -- "data/tools/${slug}.json" 2>/dev/null || true

  # Phase 2: Deterministic diff
  echo "  [$slug] Phase 2: Diff"
  if [[ ! -f "findings/${slug}.json" ]]; then
    echo "  $slug: no findings file — agent may have failed"
    echo ""
    return
  fi

  if ! jq empty "findings/${slug}.json" 2>/dev/null; then
    echo "  $slug: findings file is not valid JSON"
    echo ""
    return
  fi

  local diff_result
  diff_result=$(./scripts/diff-findings.sh "findings/${slug}.json" "data/tools/${slug}.json")
  echo "$diff_result" > "diff-results/${slug}.json"

  # Coverage gate: stored price fields with no extracted value were never checked.
  local uncovered
  uncovered=$(echo "$diff_result" | jq -r '.uncovered_plans // [] | join(", ")')
  if [[ -n "$uncovered" ]]; then
    echo "  ⚠️ $slug: PLAN COVERAGE GAP — no price extracted, unchecked this cycle: $uncovered"
  fi

  local has_changes
  has_changes=$(echo "$diff_result" | jq -r '.has_changes')
  local finding_status
  finding_status=$(echo "$diff_result" | jq -r '.status // "unknown"')

  if [[ "$has_changes" != "true" ]]; then
    if [[ "$finding_status" == "unverified" ]]; then
      echo "  ⚠️ $slug: UNVERIFIED — extraction failed, no comparison"
    else
      echo "  ✅ $slug: verified — no price changes"
    fi
    echo ""
    return
  fi

  echo "  $slug: changes detected:"
  echo "$diff_result" | jq -r '.changes[] | "    \(.plan_id) \(.field): \(.old) → \(.new)"'

  # Phase 3: Validate (clean slate, narrow scope)
  echo "  [$slug] Phase 3: Validate"
  local validate_logfile="logs/${slug}-validate.log"
  local source_url
  source_url=$(echo "$diff_result" | jq -r '.source_url // "unknown"')
  local changes_summary
  changes_summary=$(echo "$diff_result" | jq -c '.changes')
  # The validator cannot read data/, and a slug outlives a rename in place
  # (cursor → Grok Build): name the tool, or it judges the page as the wrong
  # vendor's (2026-12-13).
  local tool_name
  tool_name=$(jq -r --arg s "$slug" '.name // $s' "data/tools/${slug}.json" 2>/dev/null || echo "$slug")

  local vprompt=$(cat <<PROMPT
Price verification for $tool_name (slug: $slug). The slug can be a former product name kept across a rename; judge the page as $tool_name's.

A research agent reports these price changes:
$changes_summary

Source URL: $source_url
If a direct fetch of the source URL returns partial or script-only content, retry it once through the rendering proxy (prepend https://r.jina.ai/ to the URL) before concluding any claim is absent.

Your task: independently verify each change.
IMPORTANT: Verify ONLY the specific changes listed above. Do not check other fields or report changes you notice independently on the page.

Special rule: any change asserting that a model, plan, or feature is "removed", "unavailable", "deprecated", or "no longer offered" requires a quoted exclusion statement from the page (e.g., "available on Pro and above", "Enterprise only", or an explicit deprecation notice). Absence-of-listing alone is not evidence — mark confirmed: false in that case. The same standard applies in the other direction: if the OLD notes value contains a date or temporal qualifier (e.g., "paused 2026-04-20", "through 2026-05-31", "(beta)") and the NEW value drops it, require a quoted vendor-page statement that the original condition no longer holds. Different wording covering a different event is not evidence of state reversal — mark confirmed: false. The same standard also applies to operator-curated transparency markers in notes (uppercase-prefixed labels like "UNVERIFIED_OVERAGE:", "UNVERIFIED:"): they signal a tracked data gap, not internal annotation. Their removal requires quoted vendor-page evidence the underlying gap is resolved — mark confirmed: false otherwise.

1. Fetch $source_url
2. For each change, confirm the NEW value appears on the page
3. Write your verdict to validated/${slug}.json with this schema:
{
  "slug": "$slug",
  "changes": [
    { "plan_id": "...", "field": "...", "old": ..., "new": ..., "confirmed": true/false, "evidence": "text from page" }
  ]
}
PROMPT
)
  # Validate with a single auto-retry: a max-turns death writes no verdict and
  # fails closed, silently holding a likely-correct change. The raised
  # --max-turns budget is the primary fix; this retry is the backstop.
  local vattempt
  for vattempt in 1 2; do
    claude -p "$vprompt" \
      --model "$MODEL" --max-turns "$VALIDATE_MAX_TURNS" \
      --allowedTools "Write,WebSearch,WebFetch" \
      --disallowedTools "Agent,Edit,Read,Bash,Glob,Grep" \
      2>&1 | tee "$validate_logfile" || true
    if [[ -f "validated/${slug}.json" ]] && jq empty "validated/${slug}.json" 2>/dev/null; then
      break
    fi
    if [[ "$vattempt" -eq 1 ]]; then
      echo "  $slug: no verdict after validate (possible max-turns) — retrying once"
    else
      echo "  $slug: validation incomplete after retry (see $validate_logfile)"
    fi
  done

  # Phase 4: Deterministic apply
  echo "  [$slug] Phase 4: Apply"
  if [[ -f "validated/${slug}.json" ]] && jq empty "validated/${slug}.json" 2>/dev/null; then
    ./scripts/apply-findings.sh "validated/${slug}.json" "data/tools/${slug}.json"
  else
    echo "  $slug: no valid verdict file — skipping apply"
  fi
  echo ""
}
export DATE MODEL RESEARCH_MAX_TURNS VALIDATE_MAX_TURNS

run_pipeline_quiet() {
  local slug="$1"
  local logfile="logs/${slug}.log"
  local validate_logfile="logs/${slug}-validate.log"
  echo "→ $slug: starting"

  # Phase 1: Research
  ./scripts/fetch-render.sh "$slug"
  if ! claude -p "Today is $DATE. Tool: $slug. Read docs/price-update.md and execute. A verbatim render of vendor.pricing_url is at fetched/${slug}.md if present. Pages named with https:// in verification_override are rendered to fetched/${slug}__*.md (file name = page URL)." \
    --model "$MODEL" --max-turns "$RESEARCH_MAX_TURNS" \
    --allowedTools "Read,Write,Glob,Grep,WebSearch,WebFetch,Bash(jq *)" \
    --disallowedTools "Agent,Edit" \
    > "$logfile" 2>&1; then
    echo "  $slug: research FAILED (see $logfile)"; return
  fi
  git checkout -- "data/tools/${slug}.json" 2>/dev/null || true

  # Phase 2: Diff
  if [[ ! -f "findings/${slug}.json" ]] || ! jq empty "findings/${slug}.json" 2>/dev/null; then
    echo "  $slug: no valid findings"; return
  fi
  local diff_result has_changes
  diff_result=$(./scripts/diff-findings.sh "findings/${slug}.json" "data/tools/${slug}.json")
  echo "$diff_result" > "diff-results/${slug}.json"
  local uncovered
  uncovered=$(echo "$diff_result" | jq -r '.uncovered_plans // [] | join(", ")')
  if [[ -n "$uncovered" ]]; then
    echo "  ⚠️ $slug: PLAN COVERAGE GAP — no price extracted, unchecked: $uncovered"
  fi
  has_changes=$(echo "$diff_result" | jq -r '.has_changes')

  if [[ "$has_changes" != "true" ]]; then
    local status
    status=$(echo "$diff_result" | jq -r '.status // "verified"')
    echo "  $slug: $status — no changes"; return
  fi

  # Phase 3: Validate
  local source_url changes_summary tool_name
  source_url=$(echo "$diff_result" | jq -r '.source_url // "unknown"')
  changes_summary=$(echo "$diff_result" | jq -c '.changes')
  # Name the tool: see run_pipeline.
  tool_name=$(jq -r --arg s "$slug" '.name // $s' "data/tools/${slug}.json" 2>/dev/null || echo "$slug")
  local vprompt="Price verification for $tool_name (slug: $slug). The slug can be a former product name kept across a rename; judge the page as $tool_name's. Changes: $changes_summary. Source: $source_url. Fetch the source URL, verify each change. If a direct fetch of the source URL returns partial or script-only content, retry it once through the rendering proxy (prepend https://r.jina.ai/ to the URL) before concluding any claim is absent. Verify ONLY the listed changes — do not check or report other fields. Special rule: 'removed/unavailable/deprecated' claims need a quoted exclusion from the page; drops of dated/temporal claims from existing notes need a quoted state-reversal from the page; drops of UPPERCASE_PREFIX: operator markers (UNVERIFIED_OVERAGE:, UNVERIFIED:) need quoted evidence the underlying gap is resolved; absence-of-listing alone → confirmed: false. Write verdict to validated/${slug}.json with schema: {slug, changes: [{plan_id, field, old, new, confirmed: bool, evidence}]}"
  local vattempt
  for vattempt in 1 2; do
    claude -p "$vprompt" \
      --model "$MODEL" --max-turns "$VALIDATE_MAX_TURNS" \
      --allowedTools "Write,WebSearch,WebFetch" \
      --disallowedTools "Agent,Edit,Read,Bash,Glob,Grep" \
      > "$validate_logfile" 2>&1 || true
    if [[ -f "validated/${slug}.json" ]] && jq empty "validated/${slug}.json" 2>/dev/null; then
      break
    fi
    [[ "$vattempt" -eq 1 ]] && echo "  $slug: no verdict after validate (possible max-turns) — retrying once"
  done

  # Phase 4: Apply
  if [[ -f "validated/${slug}.json" ]] && jq empty "validated/${slug}.json" 2>/dev/null; then
    ./scripts/apply-findings.sh "validated/${slug}.json" "data/tools/${slug}.json"
    echo "  $slug: changes applied"
  else
    echo "  $slug: no valid verdict — skipped"
  fi
}
export -f run_pipeline_quiet

if [[ "$PARALLEL" -eq 1 ]]; then
  for slug in "${SLUGS[@]}"; do
    run_pipeline "$slug"
  done
else
  echo "Parallel mode — output in logs/"
  printf '%s\n' "${SLUGS[@]}" | xargs -P "$PARALLEL" -I{} bash -c 'run_pipeline_quiet "$@"' _ {}
fi

echo ""

# Generate changelog entries from diffs
echo "Generating changelog entries..."
entries=()
old_snap=$(mktemp -d)
trap 'rm -rf "$old_snap"' EXIT
for slug in "${SLUGS[@]}"; do
  git show HEAD:"data/tools/${slug}.json" 2>/dev/null > "$old_snap/${slug}.json" || echo '{}' > "$old_snap/${slug}.json"
  entry=$(./scripts/generate-changelog-entry.sh \
    "$old_snap/${slug}.json" \
    "data/tools/${slug}.json" \
    "$slug" "$DATE" || true)
  if [[ -n "$entry" ]]; then
    entries+=("$entry")
    echo "  changelog: $slug"
  fi
done
rm -rf "$old_snap"
trap - EXIT
if [[ ${#entries[@]} -gt 0 ]]; then
  new_json=$(printf '%s\n' "${entries[@]}" | jq -s '.')
  tmpfile=$(mktemp "public/v1/changelog.json.XXXXXX")
  trap 'rm -f "$tmpfile"' EXIT
  jq --argjson new "$new_json" \
    '.changes = ($new + .changes) | .meta.updated_at = (now | strftime("%Y-%m-%dT%H:%M:%SZ")) | .meta.version = (now | strftime("%Y-%m-%d"))' \
    public/v1/changelog.json > "$tmpfile"
  mv "$tmpfile" public/v1/changelog.json
  trap - EXIT
  echo "Generated ${#entries[@]} changelog entries"
fi

echo ""
echo "Post-processing..."
ASSEMBLE_DATE="$DATE" ./scripts/assemble.sh
./scripts/generate-index.sh
./scripts/validate.sh
echo ""
./scripts/diff-summary.sh "${SLUGS[@]}"
echo ""
echo "Done. Logs in logs/, findings in findings/, verdicts in validated/"

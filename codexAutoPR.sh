#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# 初回セットアップ
#   brew install jq gh codex
#   gh auth login
#   # PR用メールが取れない場合: gh auth refresh -h github.com -s user:email
#
# 実行権限:
#   chmod +x /abs/path/make_refactoring_pr.sh
#
# 手動実行:
#   /abs/path/make_refactoring_pr.sh
#   TRACE=1 /abs/path/make_refactoring_pr.sh   # 詳細トレース
#
# 5時間おき（crontab -e）:
#   0 */5 * * * /abs/path/make_refactoring_pr.sh
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail
set -o errtrace
on_error(){ echo "[ERROR exit=$?] ${BASH_SOURCE[1]}:${BASH_LINENO[0]} -> '${BASH_COMMAND}'"; }
trap on_error ERR
[[ "${TRACE:-0}" = "1" ]] && set -x

# PATH（cron対策）
export PATH="/opt/homebrew/bin:/usr/local/bin:${PATH:-/usr/bin:/bin:/usr/sbin:/sbin}"

# 位置
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
MANIFEST_FILE="$SCRIPT_DIR/repos.json"
LOG_DIR="$SCRIPT_DIR/logs"
RUN_ID="$(date +%Y%m%d-%H%M%S)"
LOG_FILE="$LOG_DIR/${RUN_ID}.log"

# ログ
mkdir -p "$LOG_DIR"
exec > >(tee -a "$LOG_FILE") 2>&1
ts_utc(){ date -u +"%Y-%m-%d %H:%M:%S UTC"; }
log(){ echo "[$(ts_utc)] $*"; }

log "=== START ==="
log "Manifest: $MANIFEST_FILE"
log "Log file: $LOG_FILE"
echo

# 依存
need(){ command -v "$1" >/dev/null 2>&1 || { echo "ERROR: '$1' が見つかりません"; exit 1; }; }
need git; need gh; need jq; need codex
gh auth status >/dev/null 2>&1 || { echo "ERROR: gh 未ログイン: gh auth login"; exit 1; }
[[ -f "$MANIFEST_FILE" ]] || { echo "ERROR: マニフェストがありません: $MANIFEST_FILE"; exit 1; }

# 設定
CODEX_PROMPT="${CODEX_PROMPT:-可読性を上げるための小さなリファクタリングをしてください}"
PR_LABEL_1="${PR_LABEL_1:-refactor}"
PR_LABEL_2="${PR_LABEL_2:-automated}"
BRANCH_PREFIX="${BRANCH_PREFIX:-codex/codexAutoPR}"   # 例: codex/codexAutoPR-main-YYYYmmdd-HHMMSS
TITLE_CHARS="${TITLE_CHARS:-32}"                      # タイトル最大長
# 大容量対策（必要なら上書き可）
MD_INCLUDE="${MD_INCLUDE:-1}"                         # 0で無効化可能
MD_MAX_FILE_BYTES="${MD_MAX_FILE_BYTES:-0}"           # 0=無制限（安全のため制限したいときは値を設定）

# Util（macOS/BSD sed 互換の安全版）
safe_name(){
  printf '%s' "$1" \
  | sed -E 's#^ssh://git@[^/]+/##; s#^git@[^:]+:##; s#^https?://[^/]+/##; s#\.git$##; s#/$##; s#/#-#g'
}
slug_from_remote(){
  printf '%s' "$1" \
  | sed -E 's#^ssh://git@[^/]+/##; s#^git@[^:]+:##; s#^https?://[^/]+/##; s#\.git$##; s#/$##'
}

# ラベル（存在するものだけ付与）
build_label_args(){
  local dir="$1" a="" have
  have="$( (cd "$dir" && gh label list --json name --jq '.[].name') 2>/dev/null || true )"
  echo "$have" | grep -Fxq "$PR_LABEL_1" && a="$a --label $PR_LABEL_1"
  echo "$have" | grep -Fxq "$PR_LABEL_2" && a="$a --label $PR_LABEL_2"
  echo "$a"
}

# 著者情報（未設定時のみ補完）
ensure_repo_git_identity(){
  local dir="$1"
  if git -C "$dir" config user.name >/dev/null 2>&1 && git -C "$dir" config user.email >/dev/null 2>&1; then
    log "Repo git identity: name='$(git -C "$dir" config user.name)' email='$(git -C "$dir" config user.email)'"
    return 0
  fi
  local name login id email
  name="$(gh api user -q '.name // .login' 2>/dev/null || true)"
  login="$(gh api user -q .login 2>/dev/null || true)"
  id="$(gh api user -q .id 2>/dev/null || true)"
  if email="$(gh api user/emails -q '.[] | select(.primary==true and .verified==true) | .email' 2>/dev/null | head -n1)"; then :; else email=""; fi
  if [[ -z "$email" || "$email" == *"{"* || "$email" != *"@"* ]]; then
    if [[ -n "${id:-}" && -n "${login:-}" ]]; then
      email="${id}+${login}@users.noreply.github.com"
    fi
  fi
  [[ -n "${name:-}"  ]] && git -C "$dir" config user.name  "$name"  || true
  [[ -n "${email:-}" ]] && git -C "$dir" config user.email "$email" || true
  log "Repo git identity (ensured): name='$(git -C "$dir" config user.name || echo unset)' email='$(git -C "$dir" config user.email || echo unset)'"
}

# 片付け
ALL_WORK_DIRS=()
cleanup_all(){
  echo; log "--- Cleaning up (trap) ---"
  for d in "${ALL_WORK_DIRS[@]:-}"; do [[ -d "$d" ]] && { echo "rm -rf $d"; rm -rf "$d"; }; done
  log "=== END ==="
}
trap cleanup_all EXIT

# サマリ用
CREATED=0; SKIPPED=0; FAILED=0

# タイトル正規化（diff 由来の再生成はしない）
normalize_title(){
  local s="$1"
  s="$(printf '%s' "$s" | tr -d '\r' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//; s/[\r\n]+/ /g; s/[[:space:]]+/ /g')"
  printf '%s' "$s" | cut -c1-"$TITLE_CHARS"
}

# 対象数
TARGET_COUNT="$(jq -r '(.repos // []) | map(select(.enabled != false)) | length' "$MANIFEST_FILE")"
[[ "${TARGET_COUNT:-0}" -eq 0 ]] && { log "対象リポジトリ（enabled=true）がありません。終了します。"; exit 0; }

# メイン
while IFS= read -r CLONE || [[ -n "$CLONE" ]]; do
  [[ -n "$CLONE" ]] || continue
  log "=== Processing: $CLONE ==="

  NAME="$(safe_name "$CLONE")"
  WORK_DIR="$SCRIPT_DIR/${NAME}-${RUN_ID}"
  echo "Cloning -> $WORK_DIR"
  ALL_WORK_DIRS+=("$WORK_DIR")

  if ! (
    set -euo pipefail

    log "[stage] clone"
    gh repo clone "$CLONE" "$WORK_DIR"

    ensure_repo_git_identity "$WORK_DIR"

    REF="$(git -C "$WORK_DIR" symbolic-ref -q --short refs/remotes/origin/HEAD || true)"
    [[ -z "$REF" ]] && { log "WARN: remote HEAD 未設定（$CLONE）→ スキップ"; exit 99; }
    BASE_BRANCH="${REF#origin/}"; log "Base branch: $BASE_BRANCH"

    NEW_BRANCH="${BRANCH_PREFIX}-${BASE_BRANCH//\//-}-${RUN_ID}"
    git -C "$WORK_DIR" checkout -B "$NEW_BRANCH" "origin/$BASE_BRANCH"
    log "[stage] branch ready: $NEW_BRANCH"

    # Codex 実行（最終応答だけ保存）
    CODEX_OUT="$WORK_DIR/_codex-last.txt"
    log "[stage] codex start"
    ( cd "$WORK_DIR" && codex exec --full-auto --output-last-message "$CODEX_OUT" "$CODEX_PROMPT" ) || true
    log "[stage] codex done"

    # 変更があるときだけ PR
    if [[ -n "$(git -C "$WORK_DIR" status --porcelain)" ]]; then
      CHANGED_FILES="$(git -C "$WORK_DIR" diff --name-only)"
      FILE_COUNT="$(printf '%s\n' "$CHANGED_FILES" | grep -c . || true)"
      DIFFSTAT="$(git -C "$WORK_DIR" diff --stat)"

      # ─ タイトルは「AI生成のまま」。diff からの生成・補正は行わない ─
      TITLE_OUT="$WORK_DIR/_codex-title.txt"
      AI_TEXT="$(sed 's/\r$//' "$CODEX_OUT" 2>/dev/null || true)"
      log "[stage] title generation start"
      (
        cd "$WORK_DIR"
        {
          echo "以下本文の実施内容を見出し1行に要約して返してください。"
          echo "制約: 改行なし・接頭辞なし・引用符/コードフェンスなし・最大 ${TITLE_CHARS} 文字。"
          echo
          echo "―― 本文ここから ――"
          printf '%s\n' "$AI_TEXT"
          echo "―― 本文ここまで ――"
        } | codex exec \
              --model gpt-5 \
              --sandbox read-only \
              --color=never \
              --output-last-message "$TITLE_OUT" \
              -c hide_agent_reasoning=true \
              -c model_reasoning_summary='"none"' \
              -c model_reasoning_effort='"minimal"' \
              -c 'mcp_servers={}' \
              -c tools.web_search=false \
              -c tools.view_image=false \
              -
      ) || true

      RAW_TITLE="$(head -n1 "$TITLE_OUT" 2>/dev/null || true)"
      PR_TITLE="$(normalize_title "${RAW_TITLE:-}")"
      [[ -z "$PR_TITLE" ]] && PR_TITLE="$(normalize_title "$(printf '%s\n' "$AI_TEXT" | head -n1)")"
      [[ -z "$PR_TITLE" ]] && PR_TITLE="update"
      log "[stage] title generation done: $PR_TITLE"

      # 一時ファイル掃除
      rm -f "$CODEX_OUT" "$TITLE_OUT" 2>/dev/null || true

      # コミット & プッシュ
      git -C "$WORK_DIR" add -A
      git -C "$WORK_DIR" commit -m "$PR_TITLE"
      HEAD_SHA="$(git -C "$WORK_DIR" rev-parse --short HEAD)"
      log "[stage] commit: $HEAD_SHA"
      git -C "$WORK_DIR" push -u origin "$NEW_BRANCH"
      log "[stage] pushed"

      # PR本文ファイル作成
      PR_BODY_FILE="$WORK_DIR/_pr_body.md"
      REMOTE_URL="$(git -C "$WORK_DIR" remote get-url origin 2>/dev/null || echo "$CLONE")"
      REPO_SLUG="$(slug_from_remote "$REMOTE_URL")"

      {
        printf '%s\n\n' "$AI_TEXT"
        cat <<META
---
**Meta**
- Repo: \`${REPO_SLUG}\`
- Base: \`${BASE_BRANCH}\`
- Source: \`${NEW_BRANCH}\`
- Commit: \`${HEAD_SHA}\`
- Time: $(ts_utc)

**Files changed:** ${FILE_COUNT}
\`\`\`
${DIFFSTAT}
\`\`\`

\`\`\`
${CHANGED_FILES}
\`\`\`

META
      } > "$PR_BODY_FILE"

      # 変更 Markdown の本文を折りたたみなしで挿入
      if [[ "$MD_INCLUDE" = "1" ]]; then
        log "[stage] markdown body embed start"
        MD_COUNT=0
        MD_BYTES=0

        # 行ごとに安全に処理（スペース対応）
        while IFS= read -r path || [[ -n "$path" ]]; do
          [[ -z "$path" ]] && continue
          # 拡張子判定（大文字小文字無視）
          case "${path,,}" in
            *.md|*.mkd|*.mkdn|*.mdown|*.markdown)
              CONTENT=""
              if CONTENT="$(git -C "$WORK_DIR" show "HEAD:$path" 2>/dev/null)"; then
                echo -e "\n---\n### ${path} (after)\n" >> "$PR_BODY_FILE"
                if (( MD_MAX_FILE_BYTES > 0 )) && (( $(printf '%s' "$CONTENT" | wc -c | tr -d ' ') > MD_MAX_FILE_BYTES )); then
                  echo "_(omitted: file too large for inline body — ${MD_MAX_FILE_BYTES} bytes limit)_" >> "$PR_BODY_FILE"
                else
                  printf '%s\n' "$CONTENT" >> "$PR_BODY_FILE"
                  b=$(printf '%s' "$CONTENT" | wc -c | tr -d ' ')
                  MD_BYTES=$((MD_BYTES + b))
                fi
                MD_COUNT=$((MD_COUNT+1))
              else
                # 削除された場合は直前の内容を掲載
                if CONTENT="$(git -C "$WORK_DIR" show "HEAD~1:$path" 2>/dev/null)"; then
                  echo -e "\n---\n### ${path} (deleted — before)\n" >> "$PR_BODY_FILE"
                  if (( MD_MAX_FILE_BYTES > 0 )) && (( $(printf '%s' "$CONTENT" | wc -c | tr -d ' ') > MD_MAX_FILE_BYTES )); then
                    echo "_(omitted: file too large for inline body — ${MD_MAX_FILE_BYTES} bytes limit)_" >> "$PR_BODY_FILE"
                  else
                    printf '%s\n' "$CONTENT" >> "$PR_BODY_FILE"
                    b=$(printf '%s' "$CONTENT" | wc -c | tr -d ' ')
                    MD_BYTES=$((MD_BYTES + b))
                  fi
                  MD_COUNT=$((MD_COUNT+1))
                fi
              fi
              ;;
            *) : ;;
          esac
        done <<< "$CHANGED_FILES"

        log "[stage] markdown body embed done: count=${MD_COUNT}, bytes=${MD_BYTES}"
      fi

      LABEL_ARGS="$(build_label_args "$WORK_DIR")"
      log "[stage] creating PR"
      set +e
      (cd "$WORK_DIR" && gh pr create --title "$PR_TITLE" --body-file "$PR_BODY_FILE" --base "$BASE_BRANCH" --head "$NEW_BRANCH" $LABEL_ARGS)
      rc=$?
      set -e
      if (( rc!=0 )); then
        log "ERROR: gh pr create に失敗（$CLONE）"
        exit 2
      fi
      PR_URL="$(cd "$WORK_DIR" && gh pr view --head "$NEW_BRANCH" --json url -q .url 2>/dev/null || true)"
      [[ -z "$PR_URL" ]] && PR_URL="(URL 取得不可)"
      log "[stage] PR opened: $PR_URL"
      log "Title    : $PR_TITLE"
      log "Branch   : $NEW_BRANCH"
      log "Changed  : ${FILE_COUNT} file(s)"
      echo "__RESULT__:CREATED:$CLONE:$PR_URL"
    else
      log "差分なし → PR スキップ: $CLONE"
      echo "__RESULT__:SKIPPED:$CLONE"
    fi
  ); then
    :
  else
    status=$?
    if [[ $status -eq 99 ]]; then
      SKIPPED=$((SKIPPED+1))
    else
      FAILED=$((FAILED+1))
    fi
  fi

  # 作業ディレクトリ削除
  if [[ -d "$WORK_DIR" ]]; then
    echo "rm -rf $WORK_DIR"
    rm -rf "$WORK_DIR" || true
  fi
  echo
done < <(jq -r '(.repos // []) | map(select(.enabled != false)) | .[].clone' "$MANIFEST_FILE")

# サマリ
CREATED=$(grep -c '^__RESULT__:CREATED:' "$LOG_FILE" || true)
SKIPPED=$(( SKIPPED + $(grep -c '^__RESULT__:SKIPPED:' "$LOG_FILE" || true) ))
log "=== SUMMARY ==="
log "Created PRs: $CREATED"
log "Skipped    : $SKIPPED"
log "Failed     : $FAILED"
#!/usr/bin/env bash
#
# Amazon Connect Contact Flow Translator (AWS CLI edition, for Amazon CloudShell)
#
# Reads an Amazon Connect contact flow, walks every block that contains
# caller-facing text (Play prompt / Get customer input / Set contact attributes /
# Set flow attributes), skips text already in the target language, asks you to
# confirm each remaining one, translates it with an Amazon Bedrock Nova model,
# and (after a final confirmation) writes the translated flow back to your
# Amazon Connect instance.
#
# Requires: aws cli v2, jq  (both preinstalled in Amazon CloudShell)
#
# Usage:
#     bash translate_flow.sh
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXTRACT_JQ="$SCRIPT_DIR/extract_text.jq"

# ----------------------------------------------------------------------------
# Prerequisites
# ----------------------------------------------------------------------------
command -v aws >/dev/null 2>&1 || { echo "未找到 aws CLI。"; exit 1; }
command -v jq  >/dev/null 2>&1 || { echo "未找到 jq。请先安装：sudo yum install -y jq"; exit 1; }
[ -f "$EXTRACT_JQ" ] || { echo "未找到 $EXTRACT_JQ，请与 translate_flow.sh 放在同一目录。"; exit 1; }

# Temp working files
WORKDIR="$(mktemp -d)"
FLOW_JSON="$WORKDIR/flow.json"
ITEMS_JSONL="$WORKDIR/items.jsonl"
cleanup() { rm -rf "$WORKDIR"; }
trap cleanup EXIT

# Flow action types whose Text / SSML parameters hold caller-facing text.
TEXT_TYPES_JSON='["MessageParticipant","GetParticipantInput"]'

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------
ask() { # prompt -> echoes answer
  local prompt="$1" reply
  read -r -p "$prompt" reply </dev/tty
  printf '%s' "$reply"
}

ask_yes_no() { # prompt -> returns 0 for yes, 1 for no
  local prompt="$1" reply
  while true; do
    read -r -p "$prompt" reply </dev/tty
    case "$reply" in
      y|Y|yes|YES) return 0 ;;
      n|N|no|NO)   return 1 ;;
      *) echo "  请输入 Y 或 N。" ;;
    esac
  done
}

# ----------------------------------------------------------------------------
# Gather inputs
# ----------------------------------------------------------------------------
echo "======================================================================"
echo " Amazon Connect 联系流程翻译工具 (Bedrock Nova)"
echo "======================================================================"

INSTANCE_ARN="$(ask $'\nAmazon Connect 实例 ARN: ')"
FLOW_ID="$(ask '联系流程 ID: ')"
LANGUAGE="$(ask '目标语言 (例如：意大利语 / 德语 / 西班牙语): ')"

echo ""
echo "请选择 Bedrock Nova 模型："
echo "  1) amazon.nova-micro-v1:0  (最快、最便宜)"
echo "  2) amazon.nova-lite-v1:0   (均衡，默认)"
echo "  3) amazon.nova-pro-v1:0    (质量最高)"
MODEL_CHOICE="$(ask '请选择 [2]: ')"
case "$MODEL_CHOICE" in
  1) BASE_MODEL_ID="amazon.nova-micro-v1:0" ;;
  3) BASE_MODEL_ID="amazon.nova-pro-v1:0" ;;
  *) BASE_MODEL_ID="amazon.nova-lite-v1:0" ;;
esac

# Parse region + instance id from the ARN.
REGION="$(printf '%s' "$INSTANCE_ARN" | awk -F: '{print $4}')"
INSTANCE_ID="$(printf '%s' "$INSTANCE_ARN" | sed -E 's#.*instance/([0-9a-fA-F-]+).*#\1#')"
[ -z "$INSTANCE_ID" ] && INSTANCE_ID="$INSTANCE_ARN"
if [ -z "$REGION" ]; then
  REGION="$(ask '无法从 ARN 中解析区域。请输入 AWS 区域 (例如 us-east-1): ')"
fi
BEDROCK_REGION="$(ask "Bedrock 区域 [$REGION]: ")"
[ -z "$BEDROCK_REGION" ] && BEDROCK_REGION="$REGION"

# Nova models require a cross-region inference profile (not the bare model ID)
# for on-demand invocation. Derive the geo prefix from the Bedrock region.
case "$BEDROCK_REGION" in
  us-*) GEO_PREFIX="us" ;;
  eu-*) GEO_PREFIX="eu" ;;
  ap-*) GEO_PREFIX="apac" ;;
  ca-*) GEO_PREFIX="us" ;;
  *)    GEO_PREFIX="us" ;;
esac
MODEL_ID="${GEO_PREFIX}.${BASE_MODEL_ID}"

echo ""
echo "  区域:         $REGION"
echo "  实例 ID:      $INSTANCE_ID"
echo "  流程 ID:      $FLOW_ID"
echo "  目标语言:     $LANGUAGE"
echo "  模型:         $MODEL_ID"

# ----------------------------------------------------------------------------
# Step 1: Permission checks
# ----------------------------------------------------------------------------
echo ""
echo "=== 步骤 1：检查权限 ==="

CALLER_ARN="$(aws sts get-caller-identity --query Arn --output text 2>/dev/null)"
if [ -z "$CALLER_ARN" ] || [ "$CALLER_ARN" = "None" ]; then
  echo "  无法获取调用者身份。是否已配置凭证？"
  exit 1
fi
echo "  调用者: $CALLER_ARN"

# Convert assumed-role session ARN -> underlying IAM role ARN for simulation.
PRINCIPAL_ARN="$CALLER_ARN"
if printf '%s' "$CALLER_ARN" | grep -q ':assumed-role/'; then
  ACCT="$(printf '%s' "$CALLER_ARN" | awk -F: '{print $5}')"
  ROLE="$(printf '%s' "$CALLER_ARN" | sed -E 's#.*assumed-role/([^/]+)/.*#\1#')"
  PRINCIPAL_ARN="arn:aws:iam::${ACCT}:role/${ROLE}"
fi

PERMS_OK=1
SIM_OUTPUT="$(aws iam simulate-principal-policy \
  --policy-source-arn "$PRINCIPAL_ARN" \
  --action-names connect:DescribeContactFlow connect:UpdateContactFlowContent connect:CreateContactFlow bedrock:InvokeModel \
  --query 'EvaluationResults[].{action:EvalActionName,decision:EvalDecision}' \
  --output json 2>/dev/null)"

if [ -n "$SIM_OUTPUT" ] && [ "$SIM_OUTPUT" != "None" ]; then
  # Policy simulation worked.
  while IFS=$'\t' read -r action decision; do
    if [ "$decision" = "allowed" ]; then
      echo "  [允许] $action: $decision"
    else
      echo "  [拒绝] $action: $decision"
      PERMS_OK=0
    fi
  done < <(printf '%s' "$SIM_OUTPUT" | jq -r '.[] | "\(.action)\t\(.decision)"')

  if [ "$PERMS_OK" -eq 1 ]; then
    echo "  已确认所有必需权限（通过策略模拟）。"
  fi
else
  # Fallback: live checks (simulation not permitted).
  echo "  无法使用 iam:SimulatePrincipalPolicy，改为实时检查。"

  if aws connect describe-contact-flow --instance-id "$INSTANCE_ID" \
       --contact-flow-id "$FLOW_ID" --region "$REGION" >/dev/null 2>&1; then
    echo "  [允许] connect:DescribeContactFlow（实时读取成功）"
  else
    echo "  [拒绝] connect:DescribeContactFlow（实时读取失败）"
    PERMS_OK=0
  fi

  TEST_MSG='[{"role":"user","content":[{"text":"Reply with: ok"}]}]'
  if aws bedrock-runtime converse --region "$BEDROCK_REGION" --model-id "$MODEL_ID" \
       --messages "$TEST_MSG" --inference-config '{"maxTokens":5,"temperature":0}' \
       >/dev/null 2>&1; then
    echo "  [允许] bedrock:InvokeModel（$MODEL_ID 实时调用成功）"
  else
    echo "  [拒绝] bedrock:InvokeModel（$MODEL_ID 实时调用失败）"
    PERMS_OK=0
  fi

  if [ "$PERMS_OK" -eq 1 ]; then
    echo "  注意：写入权限（connect:UpdateContactFlowContent / connect:CreateContactFlow）"
    echo "  无法在此预先验证，只会在最后的更新步骤、经你确认后才会使用。"
  fi
fi

if [ "$PERMS_OK" -ne 1 ]; then
  echo ""
  echo "缺少必需权限。请授予上面列出的 IAM 操作权限，"
  echo "并为 $MODEL_ID 开启 Bedrock 模型访问权限，然后重新运行。"
  exit 1
fi

# ----------------------------------------------------------------------------
# Step 2: Fetch the flow
# ----------------------------------------------------------------------------
echo ""
echo "=== 步骤 2：获取联系流程 ==="
DESCRIBE="$(aws connect describe-contact-flow \
  --instance-id "$INSTANCE_ID" --contact-flow-id "$FLOW_ID" \
  --region "$REGION" --output json 2>&1)"
if [ $? -ne 0 ]; then
  echo "  读取流程失败："
  echo "$DESCRIBE"
  exit 1
fi

FLOW_NAME="$(printf '%s' "$DESCRIBE" | jq -r '.ContactFlow.Name')"
FLOW_TYPE="$(printf '%s' "$DESCRIBE" | jq -r '.ContactFlow.Type')"
# .Content is a JSON string; -r gives the raw flow JSON.
printf '%s' "$DESCRIBE" | jq -r '.ContactFlow.Content' > "$FLOW_JSON"

if ! jq empty "$FLOW_JSON" >/dev/null 2>&1; then
  echo "  流程内容不是有效的 JSON。"
  exit 1
fi
echo "  名称: $FLOW_NAME   类型: $FLOW_TYPE"

# ----------------------------------------------------------------------------
# Step 3: Extract translatable text items
# ----------------------------------------------------------------------------
# extract_text.jq emits one compact JSON object per line:
#   {idx, type, kind, field, container, attr, text}
jq -c --argjson types "$TEXT_TYPES_JSON" -f "$EXTRACT_JQ" "$FLOW_JSON" > "$ITEMS_JSONL"

FOUND="$(wc -l < "$ITEMS_JSONL" | tr -d ' ')"
if [ "$FOUND" -eq 0 ]; then
  echo ""
  echo "在此流程中未找到可翻译的文本（Play prompt / Get customer input /"
  echo "Set contact attributes / Set flow attributes）。无需处理。"
  exit 0
fi

# Label lookup for display.
label_for() {
  case "$1" in
    MessageParticipant) echo "Play prompt（播放提示）" ;;
    GetParticipantInput) echo "Get customer input（获取客户输入）" ;;
    UpdateContactAttributes|UpdateContactData) echo "Set contact attributes（设置联系属性）" ;;
    UpdateFlowAttributes) echo "Set flow attributes（设置流程属性）" ;;
    *) echo "$1" ;;
  esac
}

SYSTEM_PROMPT="You are a professional translator for Amazon Connect contact-center prompts. Translate the user's text into ${LANGUAGE}. Rules: 1) Output ONLY the translation, with no quotes, labels, or commentary. 2) Preserve any SSML tags (e.g. <speak>, <break>, <prosody>) exactly. 3) Do NOT translate or alter Amazon Connect attribute references such as \$.Attributes.Name, \$.StoredCustomerInput, \$.External.x, or text inside {{double braces}}. Keep them verbatim. 4) Keep the tone natural and suitable for spoken IVR audio."
SYSTEM_JSON="$(jq -nc --arg s "$SYSTEM_PROMPT" '[{text:$s}]')"

# Language detector: returns 0 if the text is already entirely in the target
# language (so it can be skipped), 1 otherwise.
DETECT_SYSTEM="You are a language detector. Decide whether the user's text is already written entirely in ${LANGUAGE}. Ignore SSML tags, numbers, punctuation, URLs, proper nouns and placeholders such as \$.Attributes.x. Answer with exactly one word: YES if it is already in ${LANGUAGE}, otherwise NO."
DETECT_SYSTEM_JSON="$(jq -nc --arg s "$DETECT_SYSTEM" '[{text:$s}]')"

is_target_language() {
  local text="$1" msg resp ans
  msg="$(jq -nc --arg t "$text" '[{role:"user",content:[{text:$t}]}]')"
  resp="$(aws bedrock-runtime converse \
    --region "$BEDROCK_REGION" --model-id "$MODEL_ID" \
    --system "$DETECT_SYSTEM_JSON" --messages "$msg" \
    --inference-config '{"maxTokens":3,"temperature":0}' \
    --output json 2>/dev/null)"
  ans="$(printf '%s' "$resp" | jq -r '.output.message.content[0].text' 2>/dev/null | tr '[:lower:]' '[:upper:]')"
  case "$ans" in
    YES*) return 0 ;;
    *)    return 1 ;;   # on uncertainty or error, keep it for confirmation
  esac
}

# Pre-filter: drop items whose text is already in the target language.
FILTERED_JSONL="$WORKDIR/items_filtered.jsonl"
: > "$FILTERED_JSONL"
AUTO_SKIPPED=0
echo ""
echo "正在检测各文本的语言，已是「${LANGUAGE}」的将自动跳过……"
while IFS= read -r item <&3; do
  TEXT="$(printf '%s' "$item" | jq -r '.text')"
  if is_target_language "$TEXT"; then
    AUTO_SKIPPED=$((AUTO_SKIPPED + 1))
    echo "  已是「${LANGUAGE}」，自动跳过：$TEXT"
  else
    printf '%s\n' "$item" >> "$FILTERED_JSONL"
  fi
done 3< "$ITEMS_JSONL"

TOTAL="$(wc -l < "$FILTERED_JSONL" | tr -d ' ')"

echo ""
echo "=== 步骤 3：共找到 $FOUND 条文本，其中 $AUTO_SKIPPED 条已是「${LANGUAGE}」自动跳过，"
echo "    需确认 $TOTAL 条。 ==="

if [ "$TOTAL" -eq 0 ]; then
  echo "所有文本都已是目标语言，无需翻译。"
  exit 0
fi

CHANGED=0
INDEX=0

# Read items from fd 3 so that interactive prompts can still read /dev/tty.
while IFS= read -r item <&3; do
  INDEX=$((INDEX + 1))
  IDX="$(printf '%s' "$item"       | jq -r '.idx')"
  TYPE="$(printf '%s' "$item"      | jq -r '.type')"
  KIND="$(printf '%s' "$item"      | jq -r '.kind')"
  FIELD="$(printf '%s' "$item"     | jq -r '.field')"
  CONTAINER="$(printf '%s' "$item" | jq -r '.container')"
  ATTR="$(printf '%s' "$item"      | jq -r '.attr')"
  TEXT="$(printf '%s' "$item"      | jq -r '.text')"
  LABEL="$(label_for "$TYPE")"

  echo ""
  echo "----------------------------------------------------------------------"
  if [ "$ATTR" != "null" ]; then
    echo "[$INDEX/$TOTAL] $LABEL (动作 #$IDX) 属性 '$ATTR'"
  else
    echo "[$INDEX/$TOTAL] $LABEL (动作 #$IDX) 字段 '$FIELD'"
  fi
  echo "  原文: $TEXT"

  if ! ask_yes_no "  是否翻译这段文本？(Y/N): "; then
    echo "  已跳过。"
    continue
  fi

  MESSAGES_JSON="$(jq -nc --arg t "$TEXT" '[{role:"user",content:[{text:$t}]}]')"
  RESP="$(aws bedrock-runtime converse \
    --region "$BEDROCK_REGION" \
    --model-id "$MODEL_ID" \
    --system "$SYSTEM_JSON" \
    --messages "$MESSAGES_JSON" \
    --inference-config '{"maxTokens":2048,"temperature":0.2}' \
    --output json 2>&1)"
  if [ $? -ne 0 ]; then
    echo "  翻译失败，保留原文不变："
    echo "  $RESP"
    continue
  fi

  TRANSLATED="$(printf '%s' "$RESP" | jq -r '.output.message.content[0].text' 2>/dev/null)"
  if [ -z "$TRANSLATED" ] || [ "$TRANSLATED" = "null" ]; then
    echo "  无法解析翻译结果，保留原文不变。"
    continue
  fi

  echo "  译文 -> $TRANSLATED"

  # Apply the change back into the working flow JSON, based on item kind.
  case "$KIND" in
    attr_nested)
      jq --argjson idx "$IDX" --arg container "$CONTAINER" --arg attr "$ATTR" --arg val "$TRANSLATED" \
        '.Actions[$idx].Parameters[$container][$attr].Value = $val' "$FLOW_JSON" > "$FLOW_JSON.tmp" \
        && mv "$FLOW_JSON.tmp" "$FLOW_JSON"
      ;;
    attr_flat)
      jq --argjson idx "$IDX" --arg container "$CONTAINER" --arg attr "$ATTR" --arg val "$TRANSLATED" \
        '.Actions[$idx].Parameters[$container][$attr] = $val' "$FLOW_JSON" > "$FLOW_JSON.tmp" \
        && mv "$FLOW_JSON.tmp" "$FLOW_JSON"
      ;;
    *)
      jq --argjson idx "$IDX" --arg field "$FIELD" --arg val "$TRANSLATED" \
        '.Actions[$idx].Parameters[$field] = $val' "$FLOW_JSON" > "$FLOW_JSON.tmp" \
        && mv "$FLOW_JSON.tmp" "$FLOW_JSON"
      ;;
  esac
  CHANGED=$((CHANGED + 1))
done 3< "$FILTERED_JSONL"

echo ""
echo "======================================================================"
echo "翻译完成。已修改 $CHANGED 条，未改动 $((TOTAL - CHANGED)) 条。"

if [ "$CHANGED" -eq 0 ]; then
  echo "没有任何改动。退出，不更新流程。"
  exit 0
fi

# ----------------------------------------------------------------------------
# Step 4: Final confirmation + update
# ----------------------------------------------------------------------------
echo ""
echo "=== 步骤 4：更新 Amazon Connect ==="

NEW_NAME="$(ask "  新流程名称 [$FLOW_NAME]: ")"
[ -z "$NEW_NAME" ] && NEW_NAME="$FLOW_NAME"

if [ "$NEW_NAME" != "$FLOW_NAME" ]; then
  echo "  名称已更改：将创建一个新的联系流程 '$NEW_NAME'。"
  echo "  原流程 '$FLOW_NAME' 保持不变。"
  if ! ask_yes_no "  是否创建并发布新流程 '$NEW_NAME'？(Y/N): "; then
    echo "  已取消。未对 Amazon Connect 做任何更改。"
    exit 0
  fi

  CREATE_OUT="$(aws connect create-contact-flow \
    --instance-id "$INSTANCE_ID" \
    --name "$NEW_NAME" \
    --type "$FLOW_TYPE" \
    --content "file://$FLOW_JSON" \
    --region "$REGION" --output json 2>&1)"
  if [ $? -ne 0 ]; then
    echo "  创建失败："
    echo "$CREATE_OUT"
    exit 1
  fi
  NEW_FLOW_ID="$(printf '%s' "$CREATE_OUT" | jq -r '.ContactFlowId')"
  NEW_FLOW_ARN="$(printf '%s' "$CREATE_OUT" | jq -r '.ContactFlowArn')"
  echo "  完成。新流程 '$NEW_NAME' 已创建并发布。"
  echo "    ContactFlowId:  $NEW_FLOW_ID"
  echo "    ContactFlowArn: $NEW_FLOW_ARN"
else
  echo "  名称未更改：将覆盖现有流程的内容"
  echo "  （这同时会发布当前生效的内容）。"
  if ! ask_yes_no "  是否更新并发布流程 '$FLOW_NAME'？(Y/N): "; then
    echo "  已取消更新。未对 Amazon Connect 做任何更改。"
    exit 0
  fi

  UPDATE_OUT="$(aws connect update-contact-flow-content \
    --instance-id "$INSTANCE_ID" \
    --contact-flow-id "$FLOW_ID" \
    --content "file://$FLOW_JSON" \
    --region "$REGION" 2>&1)"
  if [ $? -ne 0 ]; then
    echo "  更新失败："
    echo "$UPDATE_OUT"
    exit 1
  fi
  echo "  完成。流程 '$FLOW_NAME' 已成功更新并发布。"
fi

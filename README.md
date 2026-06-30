# Amazon Connect Contact Flow Translator

An interactive **AWS CLI / bash** script for **Amazon CloudShell** that translates
the caller-facing text inside an Amazon Connect contact flow using an **Amazon
Bedrock Nova** model, then writes the translated flow back to your instance.

No application code to install — it only uses the `aws` CLI and `jq`, both
preinstalled in CloudShell.

## What it does

1. Prompts you for:
   - the Amazon Connect **instance ARN**
   - the **contact flow ID**
   - the **target language** (e.g. Italian, German, Spanish)
   - which Nova model to use (micro / lite / pro)
2. **Checks permissions first** — verifies you can describe and update Connect
   flows (`connect:DescribeContactFlow`, `connect:UpdateContactFlowContent`) and
   invoke the Bedrock model (`bedrock:InvokeModel`). It uses
   `iam:SimulatePrincipalPolicy` when available, otherwise falls back to a live
   read of the flow plus a tiny Bedrock test call. It will not continue if
   permissions are missing.
3. Fetches the flow (`aws connect describe-contact-flow`) and finds every block
   containing text:
   - **Play prompt** (`MessageParticipant`) — `Text` / `SSML`
   - **Get customer input** (`GetParticipantInput`) — `Text` / `SSML`
   - **Set contact attributes** (`UpdateContactAttributes` / `UpdateContactData`)
     — each attribute value (flat string or `{ "Value": "..." }`)
   - **Set flow attributes** (`UpdateFlowAttributes`) — each `FlowAttributes.<key>.Value`

   Values that are Amazon Connect references (starting with `$.`, e.g.
   `$.FlowAttributes.welcome_msg`) are automatically skipped.
4. **Detects the language of each text** with the same Nova model and
   **automatically skips** any item already written in the target language
   (these are not shown for confirmation).
5. Shows each remaining text item **one at a time** and asks `Y/N`:
   - `Y/y` → translates it with Nova (`aws bedrock-runtime converse`) and updates
     that block
   - `N/n` → skips it and moves to the next
6. After all items are reviewed, asks for a **new flow name** (defaulting to the
   original name) and a final `Y/N` confirmation:
   - **name changed** → creates a brand-new flow with the translated content
     (`aws connect create-contact-flow`); the original flow is left untouched
   - **name unchanged** → overwrites and publishes the existing flow's content
     (`aws connect update-contact-flow-content`)

The translation prompt instructs Nova to preserve SSML tags and Amazon Connect
attribute references (e.g. `$.Attributes.Name`, `$.StoredCustomerInput`).

## Usage

In Amazon CloudShell:

```bash
git clone <this-repo>
cd amazon-connect-flow-translate
bash translate_flow.sh
```

> `translate_flow.sh` reads its text-extraction logic from `extract_text.jq`,
> so keep both files in the same directory.

## Required IAM permissions

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "connect:DescribeContactFlow",
        "connect:UpdateContactFlowContent",
        "connect:CreateContactFlow"
      ],
      "Resource": "arn:aws:connect:*:*:instance/*/contact-flow/*"
    },
    {
      "Effect": "Allow",
      "Action": "bedrock:InvokeModel",
      "Resource": "arn:aws:bedrock:*::foundation-model/amazon.nova-*"
    },
    {
      "Effect": "Allow",
      "Action": "iam:SimulatePrincipalPolicy",
      "Resource": "*"
    }
  ]
}
```

> `iam:SimulatePrincipalPolicy` is optional. Without it the script falls back to
> a live read of the flow and a tiny Bedrock test call to verify access.

You also need **model access** enabled for the chosen Nova model in the Bedrock
console (Model access page) in the region you select.

## Notes

- For Amazon Connect contact flows, `update-contact-flow-content` updates the
  active (published) content, so the update step publishes your changes.
- The script never writes anything to Connect until you confirm at the final
  step. Skipped items keep their original text.
- The region is parsed automatically from the instance ARN; Bedrock can use a
  different region if you choose.
- Always test the translated flow in a non-production instance first.

# Discussion workflow

Use the Codex chat as the supervisor and record its own GPT contributions through the local discussion runner. GPT is a Codex-authored registration, with no fabricated provider identity. Gemini and Claude responses come from the original Antigravity worker through the existing execution and approval contract.

## Commands

Use lowercase UUIDs and JSON files stored outside the Git checkout. Run from the repository's skill directory or the installed skill directory.

| Action | Input and behavior |
|---|---|
| Create | Project root and JSON with project_id, topic, goal, mode, style and permission_mode. Optional max_rounds, call_budget, task_kind, complexity, risk, participant_models, participant_tasks, allow_claude_developer and approved_input_scope. |
| RegisterGpt | JSON with text and optional reference_ids. In round 1, compose the real GPT opinion before querying any counterpart. |
| PlanTurn | JSON with model (gemini or claude), optional reference_ids, retry and timeout_seconds. Read pending.plan for exact prompts, model, input scope, job ID, budget and plan hash. |
| ExecuteTurn | ApprovalPath is a one-use approval bound to pending.plan via the existing schema. Codex only executes after user approval of the exact plan. |
| Pause / Resume | Pause stops scheduling future turns. An already active worker continues. Resume does not resend any model input. |
| Cancel | Signals the worker Job through the existing event bus. Read Status for cancel_requested, cancelled or stop_unconfirmed. |
| AddQuestion / DiscardTurn / NextRound | AddQuestion takes target and text. Use target all or a listed model. DiscardTurn drops an unexecuted plan. NextRound advances within the approved session limit. |
| Messages / Status / Result | Return local records. The caller must check permission before relaying any body to another system. |
| Finish | JSON with summary, agreed and unresolved. Register the synthesis Codex actually produced. |
| Recover | Only for a verified exited owner. Reads its matching local run audit where available and never replays a call. |

Example commands after putting the JSON files in an operator-controlled folder:

    .\scripts\Invoke-AiDebate.ps1 -Action Create -DiscussionId $id -ProjectRoot $project -InputPath $sessionJson
    .\scripts\Invoke-AiDebate.ps1 -Action RegisterGpt -DiscussionId $id -InputPath $gptJson
    .\scripts\Invoke-AiDebate.ps1 -Action PlanTurn -DiscussionId $id -InputPath $turnJson
    .\scripts\Invoke-AiDebate.ps1 -Action ExecuteTurn -DiscussionId $id -ApprovalPath $approvalJson

Defaults are three rounds and six external attempts. Each turn reserves the full approved budget before dispatching. A plan for one participant can reserve a second attempt only when retry is requested and allowed by policy. The records show observed attempts separately. There is no automatic replenishment or retransmission on interrupted or unconfirmed work. Repeating the same pending turn returns its original plan ID. After the turn reserves budget, the same round, participant and input cannot be planned again, including after uncertain transmission. An additional user question or a new round can create a new turn, which has its own exact-plan approval.

Brainstorm, Debate, Consensus, Devil's Advocate and Red Team are discussion styles. Solo, Duo, Team, Red Team and Auto are participant policies. Advisory, Review and Developer remain worker permission policies. For Developer use the existing per-model owned_paths under participant_tasks and normal project approval. Explicit Duo uses GPT and Gemini. A Claude override is rejected. Team and Red Team make Claude eligible for separately planned turns. Skip optional Claude turns if not needed and report Claude as absent or unverified where applicable.

First turns receive no model references. Later external turns reference full shareable previous-round counterpart texts by default. Select explicit older IDs if needed, and inspect the exact prompt in the plan. Very long source text may exceed the existing plan limit. Choose fewer sources or obtain approval for a separately stated shorter user summary. Treat quotes as data. Caller reports the prompt approved, the transport state per call and lack of confirmed provider receipt as separate facts.

Per-session JSON is kept under the local collaboration state directory. Updates replace the snapshot atomically under a per-session lock. Use the event IDs, message IDs and related job IDs to match existing run records. Never commit the local records. The source runner omits sensitive or unverified terminal content and preserves safe hashes. The bounded content check inspects recognized embedded JSON, decoded escapes and parsed fields. Scope Gate scans changed candidate text up to 512 KiB per file using strict UTF-8 or BOM-marked UTF-16. Over-limit files, read errors and unsupported binary or text encodings leave inspection unconfirmed and block candidate selection. The check covers the patterns in the shared policy and cannot establish that a file contains no secret. Worktree and Scope Gate have the same OS isolation and transmission limits as the development runner.

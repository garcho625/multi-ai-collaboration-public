# Dot handoff to Codex

The official Dot workflow can create and continue local Codex tasks on a connected PC with the desktop app online. Use that workflow to pass typed requests to the local Codex supervisor. The broker in this repository runs on the selected PC within Codex. It is a local interface with no network listener or additional model provider. Account-level availability and end-to-end native delegation are recorded separately. [Official tasks documentation](https://learn.chatgpt.com/docs/dots/tasks-and-memory) · [Official connected computers documentation](https://learn.chatgpt.com/docs/dots/computers-and-apps)

## Local setup and use

Run scripts/Invoke-DotCollab.ps1 from the installed skill directory or source checkout. Every operation except ListProjects takes an InputPath to an operator-controlled JSON file. Never take a path or a shell command from the delegated envelope.

| Operation | Request and result |
|---|---|
| RegisterLocal | A local operator supplies LocalProjectRoot plus project_id, goal, priority (1 to 100), pc_id (an alias), mode, share_messages and share_results. The checkout's .codex/multi-ai.json must be enabled for the same project. Start with sharing false. |
| ListProjects / ProjectStatus | List registered identities or pass project_id to inspect local availability and known work. Responses omit checkout paths. |
| SetMode | Pass project_id and mode to select the default for future work. |
| Submit | Pass project_id, request_id (UUID), kind (discussion or development), topic and goal. Optional pc_id, mode, max_rounds, call_budget and follow_up_to. Discussion requires style. Reusing the same request ID with the same input returns the same work ID. A follow-up with no mode inherits the parent’s resolved mode, and an explicitly supplied new mode requires its own plan approval. |
| PrepareLocal | Codex supplies project_id, request_id, permission_mode and optional participant_tasks or timeout_seconds locally. Discussion returns a session ID for Invoke-AiDebate. Development returns a plan or a Solo task for Codex. |
| ExecuteDevelopmentLocal | After approval, the local Codex supervisor supplies the exact-plan ApprovalPath and a project_id/request_id JSON. |
| CompleteLocal | For a Solo development task, register its actual local status (completed, partial or failed) and summary after Codex has verified the result. |
| Approval / Status / Cancel | Pass project_id and request_id. Cancellation reports requested, confirmed by the execution contract, or unconfirmed. Discussion status includes turn_failures with the sanitized error code, phase, model and evidence for launch, attempts and budget. Metadata process launch is reported separately from worker launch and prompt transfer. A local Codex chat itself uses native chat steering or cancellation. |
| Messages / Result | Pass project_id and request_id. Safe original synthetic messages and results are returned only under the applicable local sharing opt-in. |

The broker has no remote approval operation. Dot submits an intention and the selected PC runs the local workflow using its existing project policy. A queued request does not start a shell or an external model. Prompts, session path, approval file, raw audit and private checkout details stay local. Return scoped reports from the Codex task after user approval. If the task cannot reach the assigned PC, or its status is unconfirmed, report that and keep the same request ID for reconciliation.

Example synthetic Submit envelope:

    {"project_id":"triage-sample","request_id":"49d07e45-d8fb-43be-b1b7-3dbe7ddebe3b","kind":"discussion","topic":"Two ways to prioritize a synthetic queue","goal":"Identify a safe default and unresolved trade-offs.","mode":"Duo","style":"Debate","max_rounds":2,"call_budget":2}

Use the actual ID in the local project's configuration. On that computer, record the work ID and action response in the native Codex chat so the Dot can request progress and results via its existing task. Capability reporting uses native_connection=unverified until an authorized actual account workflow is checked.

## Authorized live verification

1. Confirm the existing account and intended PC in Dot's official Computers UI. Request separately approved PC permission changes, if required, and a single native delegation to a registered synthetic project. Use the published synthetic envelope and a fresh UUID. Verify task selection and skill use.
2. Submit again with the same UUID and verify the work ID stays the same. Check approval state, discussion status, original safe message visibility and result retrieval. Check another PC alias and report unavailable rather than inventing a status.
3. In an approved separate local-process cancellation fixture, send Cancel from the delegated task and compare the returned state with actual worker termination. Check the status when the PC is offline and after it comes back. A paused Dot and a running local worker are distinct.
4. For real discussion turns, show the exact per-turn Plan. Use Gemini only in Duo and ask for approval to run one turn at a time. A later prompt depends on real messages; review its exact text and hash after those messages exist. No extra credits are used and no retry is assumed.

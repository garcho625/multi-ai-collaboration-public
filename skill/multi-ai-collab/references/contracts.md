# 멀티 AI 협업 호출 계약

## 1. 프로젝트 정책 (`.codex/multi-ai.json`)

프로젝트 루트의 `.codex/multi-ai.json`은 기존 `schema_version: 1`과 확장 `schema_version: 2`를 모두 지원한다. 파일이 없거나 `enabled: false`이면 항상 `Solo`다.

- 필수 필드: `schema_version` (`1`|`2`), `project_id`, `enabled`, `models` (`gemini`·`claude` 배열), `max_calls` (공통 상한 3), `allow_parallel`, `allow_retry`
- 선택 필드 (확장):
  - `default_permission_mode` (별칭 `default_profile`): `Advisory`(기본), `Review`, `Developer` (`analysis`→`Advisory`, `autonomous`→`Developer` 호환)
  - `allowed_permission_modes` (별칭 `allowed_profiles`): 허용 권한 모드 배열 (미지정 시 `Advisory` 및 기본값)
  - `worktree`: `required_for_parallel`(기본), `always`, `disabled`
  - `branch_prefix`: Worktree 임시 브랜치 접두사 (기본 `collab/`)
  - `allowed_paths`: 외부 AI 수정 허용 경로 글롭 목록
  - `protected_paths`: 외부 AI 수정 금지 보호 경로 글롭 목록 (`defaults.json`의 `.git/**`, `.codex/**`, `.env*`와 병합)
  - `allow_project_extensions`: 프로젝트 `AGENTS.md`/`GEMINI.md`/`.agents/` 확장 허용 여부 (`Developer` 기본 `true`)
  - `require_os_sandbox_for_advisory`: Windows 11 OS 터미널 샌드박스 강제 여부 (기본 `false`)

## 2. 권한 모드별 경계

| 권한 모드 | 작업 공간 | 세션 정책 | 허용 작업 | 차단 및 검증 |
|---|---|---|---|---|
| `Advisory` | 빈 임시 폴더 | `agy-session.json` (`strict`, 전체 `deny`, `text-only`) | 텍스트 분석·설계·리뷰 (합성 입력) | `init` `strict`/`text-only` 확인, 사후 `step_types` 도구 사용 금지 (`ISOLATION_SIGNAL`) |
| `Review` | 워커별 독립 읽기용 Git Worktree | `agy-review-session.json` (`read_file(<ws>)`만 허용, 쓰기·명령·웹·MCP `deny`) | 저장소 읽기 전용 코드 리뷰·감사 | 읽기 전용 도구만 허용, 사후 `Scope Gate`에서 변경 파일 0개 검증 |
| `Developer` | 워커별 독립 Git Worktree | `agy-dev-session.json` (`accept-edits`, `request-review`, Worktree/임시폴더 `write_file`·일반 명령·웹·MCP `allow`, 치명적 시스템 삭제·시스템 경로 `deny`) | `owned_paths` 내 구현·수정·테스트·빌드 및 프로젝트 확장 활용 | `Plan`에서 `owned_paths` 중복/`protected_paths` 차단, 사후 `Scope Gate`로 소유 범위, 변경 내용의 시크릿, 원본 저장소와 검사 대상 Git 메타데이터 확인 |

세 모드 모두 Google LLC 서명 검증, `useG1Credits: false`, `modelProvider: ""`, 1회용 승인(`job_id`), 호출 예산, 타임아웃, Job Object 하위 프로세스 종료, 민감정보 스캔을 필수로 적용한다.

## 3. 계획 (`Action Plan`) 및 승인

`Action Plan`은 외부 모델을 호출하지 않는다.

- 요청 필수 필드: `schema_version`, `job_id`, `project_id`, `mode`, `task_kind`, `complexity`, `approved_input_scope`, `call_budget`, `execution`, `retry`
- 선택 필드: `permission_mode`(별칭 `execution_profile`), `timeout_seconds` (`Advisory`/`Review` 기본 90초·최대 120초, `Developer` 기본 180초·최대 600초), `roles`, `participant_tasks` (`gemini`/`claude`별 `role`, `owned_paths`, `instructions`)
- `task_kind` 및 `role`: `design`, `review`, `general`, `implement`, `fix`, `test`, `refactor`, `research`
- `approved_input_scope`: `Advisory`는 `synthetic`, `Review`·`Developer`는 `synthetic` 또는 `project_scoped`
- `Developer` 모드에서 모든 참가자는 비어 있지 않은 `owned_paths`를 가져야 하며, 참가자 간 겹침(`SCOPE_CONFLICT`)이나 `protected_paths` 겹침(`PROTECTED_PATH_VIOLATION`) 시 계획을 차단한다.

승인 파일(`-ApprovalPath`)은 사용자 승인 뒤 `plan_sha256`과 결합해 생성하며, 같은 `job_id`는 재실행하지 않는다.

## 4. 사전 점검 (`Action Check`), 호환성 및 실행 결과

- `Action Check`는 프롬프트를 보내지 않고 빈 `Advisory` `stream-json` 세션으로 `init` 정책을 확인한다.
- 전역 `~/.gemini/` 확장 존재(`GLOBAL_MCP_PRESENT`, `GLOBAL_HOOKS_PRESENT`, `GLOBAL_EXTENSIONS_PRESENT`, `GLOBAL_RULES_PRESENT`, `GLOBAL_BILLING_OVERRIDDEN`), PowerShell 5.1/7 호스트 차이(`SHELL_HOST_DIFFERS`), Windows 10 샌드박스 미지원(`OS_SANDBOX_UNAVAILABLE`), 공식 서명이 유효한 CLI 자동 업데이트(`CLI_UPDATED`, `machine.json` 해시 원자적 갱신)는 **차단하지 않고 `warnings` 배열로 보고**한다.
- 실행 결과는 `schema_version`, `job_id`, `mode`, `permission_mode`, `source`, `state`, `attempts`, `results`, `events`, `warnings`, `os_sandbox_supported`, `run_log_path`(`Review`/`Developer`), `error`를 반환한다.
- `Developer` 각 호출 결과에는 `owned_paths`, `tool_calls`, `permission_notices`, `worktree_path`, `worktree_branch`, `scope_gate`, `apply_eligible`이 포함된다.
- `scope_gate`는 `changed_files`, `in_scope_files`, `out_of_scope_files`, `protected_violations`, `external_repo_changes`, `git_metadata_violations`, `system_config_changed`, `secret_violations`, `diff_stat`, `scope_passed`, `secrets_passed`, `apply_eligible`을 기록한다.
- `scope_passed`가 `false`이면 `status: "scope_violation"`, `apply_eligible: false`로 기록하고 Worktree와 변경 내역을 보존한다(자동 반영 금지, 임의 폐기 금지). `secrets_passed`가 `false`이면 `status: "secret_blocked"`, `apply_eligible: false`로 차단한다.


### 승인과 사후 검사

공개 Plan의 target은 프로젝트 경로, 프로젝트 정책·세션 설정 해시와 Review/Developer의 Git 기준 커밋을 기록한다. Advisory는 에이전트 정의 해시도 포함한다. 이전 버전의 승인 파일은 새 계획으로 다시 승인받아야 한다. 실행기는 작업별 events.ndjson에 진행을 추가하고 완료 시 run.json을 기록한다. 검사가 실패하면 inspection_failed 또는 기존 모델 실패 상태와 검사 실패 상세를 함께 반환하고 적용 후보는 false다. 검사 패스·모델 성공을 모두 만족해도 적용은 별도 검토 작업이다.


### 모델 선택과 증거 계약

명시적 Duo는 Gemini만 외부 참여자로 허용하며 충돌하는 프로젝트·요청 재정의는 DUO_MODEL_CONFLICT로 거부한다. Team은 Gemini와 Claude, Red Team은 Claude를 기본으로 한다. Auto의 복합 일반 설계·개발도 Gemini 위주이며, 높은 위험도의 독립 검토와 보안은 Claude를 선별한다. 프로젝트의 mode_models 또는 요청의 participant_models로 승인 가능한 모델군 안에서 조정할 수 있다. allow_claude_developer: true는 명시적 요청 이후 설정하며 계획에 포함한다. 모델별 혼합 권한은 아직 구현하지 않았으므로 통합 뒤 새 기준 커밋에서 별도 Review 계획을 만든다.

참가자 optional_tools와 required_tools는 도구 이름 목록이다. 필수 도구는 마지막으로 관측한 대상 결과가 성공이어야 한다. 미확인 도구 결과, 필수 도구 거부 및 승인되지 않은 일반 오류는 검토 보류다. 출처는 Google headless 계약의 tool_info.output 또는 tool_info.error 및 로컬에서 보존된 스트림이다. DONE만 있는 결과는 미확인이다. 도구 실행 성공으로 테스트의 정확성까지 보증할 수 없으므로 Codex가 독립 확인한다. 민감정보 검사를 거친 오류 설명만 기록한다.

depends_on은 같은 계획의 선행 모델군이다. 순환 의존성은 거부하고 의존 계획을 직렬 실행한다. 선행 결과에 성공이 없으면 후속 호출을 차감하거나 시작하지 않는다. 이 계약은 결과·파일을 워커 간에 복사하지 않는다. 선행 산출물을 실제 입력으로 쓰려면 통합 후 새 계획에 기준 커밋을 승인한다. [Google headless CLI](https://antigravity.google/docs/cli/headless/)

## 이벤트 계약 v2와 로컬 상태 조회

기존 seq, event_type, job_id, call_id, timestamp_utc, source, payload를 유지한다. 새 이벤트는 schema_version=2, 작업 안에서 안정적인 event_id, project_id, worker_id, approval_ref, plan_sha256을 함께 제공한다. 실행에 해당하지 않는 필드는 비어 있을 수 있다. 기존 Plan 및 Execute 결과의 최상위 스키마는 유지한다. 토론 ID와 라운드 ID는 추후 토론 이벤트에서 확장한다.

- call_attempted는 승인 예산 내 시도의 내구성 있는 예약이다. worker_started는 관리 프로세스의 기동이고 worker_input_started는 중단 확정과 같은 공유 뮤텍스 안에서 신선한 stdin 파이프의 첫 바이트를 실제로 쓴 경계다. worker_input_sent는 전체 파이프 쓰기가 끝났음을 뜻한다. 입력의 나머지는 뮤텍스 밖에서 쓰며, 늦은 중단이나 파이프 오류는 부분 전송 또는 미확인으로 남을 수 있다. 서비스 수신 확인은 별도이며 현재 계약은 이를 확정하지 않는다.
- worker_exited와 worker_output_closed는 별도이며, 공유 실행 오류 알림은 일반 완료 알림보다 먼저 처리한다. call_finished와 scope_rechecked의 반영 정보는 잠정이다. candidate_revoked는 공통 오류로 완료 후보가 철회된 기록이다. job_finalized의 eligible_call_ids만 최종 후보를 나타내며 파일 통합 권한은 제공하지 않는다.
- Invoke-Agy.ps1 -Action Status -JobId <UUID>는 해당 PC에 있는 NDJSON을 읽어 작업 상태를 복원한다. 역순 레코드는 seq로 복원하고 동일 레코드는 중복 제거한다. 손상·충돌 기록은 journal_incomplete다. 최종화 전 전송 여부가 확인되지 않은 시도는 input_unconfirmed로 남고 자동 재전송되지 않는다. Status의 replay_only는 계속 true다. journal_state는 기록상 단계이고, live_status는 PID·프로세스 생성 시각·실행별 운영체제 세션 핸들을 함께 확인한 근거와 확인 시각을 제공한다. 확인 불가 시 unknown, 확인된 소유자 소멸 또는 PID 재사용은 interrupted다. 종료 이벤트의 판정이 우선하며 stop_unconfirmed는 별도로 유지한다. 동일 job_id의 승인 영수증은 재사용되지 않는다.
- 이벤트 재생은 실행 명령이나 결과 반영을 시작하지 않는다. 응답은 기존 로컬 run.json에 보존한다. model_status, model_error, collection_error, process_state, stop_requested, stop_status, job_block_reason, scope_gate 및 apply_eligible은 별개다. 동시에 끝난 워커의 확인 가능한 응답과 오류는 공통 중단 뒤에도 수집한다. 최종 재검사에서 공통 오류 또는 검사 미완료가 확인되면 관련 후보를 모두 보류하며, final_inspection_errors에 첫 실행 오류와 구별하여 남긴다. 개별 Scope Gate 위반은 해당 작업의 후보만 제외한다. 별도 정제·요약은 원래 응답을 대체하지 않는다. 감사 기록을 저장할 수 없으면 새 외부 입력을 보내지 않는다.


### 공통 오류와 독립적인 종결 근거

실행 중 Scope Gate와 최종 재검사는 같은 분류를 사용한다. 공유 설정 변경은 SYSTEM_CONFIG_CHANGED, 원본 저장소 변경은 ORIGINAL_REPO_CHANGED, 공유 Git 메타데이터 변경은 SHARED_GIT_METADATA_CHANGED, 민감정보 검출은 SECRET_DETECTED다. 완료 여부나 필수 결과가 미확인인 검사와 검사 예외는 GIT_INSPECTION_FAILED로 처리한다. 승인 정책 불일치와 실행 격리 오류도 공통 차단 사유다. 담당 경로·보호 경로 위반과 워커 자신의 HEAD 변경은 해당 결과에만 적용한다. 모델별 QUOTA 및 일반 모델 실패는 독립 작업을 중단시키지 않는다. 최초 공통 오류와 후속 Scope Gate 오류들을 보존하고 모든 필수 재검사 뒤에만 최종 후보를 발행한다.

중단 요청 즉시 입력 진입을 막고 각 Job의 종료를 요청한다. 첫 바이트 경계의 확인은 별도로 최대 1초 기다리며 confirmed, timed_out, owner_abandoned, unverifiable 중 하나를 기록한다. 전송 측의 뮤텍스 획득도 최대 1초로 제한하며 획득 실패나 포기된 뮤텍스는 새 쓰기를 허용하지 않는다. 이미 경계를 통과한 입력의 종료 또는 전달 여부가 불명확할 수 있고, 이 경우 자동 재전송하지 않는다.

모델 종결 근거는 wrapper 종료 코드나 취소, 시간 초과와 별도로 검사한다. 하나의 유효한 종결 이벤트에서 확인한 응답·모델 오류를 보존하되 프로세스 상태와 실패에 따른 반영 차단을 유지한다. 상충 또는 손상된 종결 이벤트는 성공 근거가 되지 않는다. model_terminal_evidence에는 정제된 발췌문과 원래 줄의 SHA-256을 기록한다. 파싱된 필드에서 민감정보가 검출되거나 JSON을 해석할 수 없는 종결 줄은 원문·발췌문을 제외하고 안전한 감사 메타데이터와 해시를 보존한다. 파싱 가능하고 안전성 검사를 통과한 상충 종결 줄만 model_terminal_source_lines에 남긴다. 출력 수집 시간 초과 시 크기 제한 안에서 이미 읽은 완전한 stdout 줄을 별도로 보존하며 수집 실패와 반영 차단은 유지한다.

INT-01~05 통합 수정에서 중첩 JSON과 이스케이프된 구조를 파싱·검사한다. 검사기는 단일 검사당 스캔 4 Mi 문자, JSON 조각 256 Ki 문자, 구조와 재귀 깊이 16, 조각 수 64개 및 토큰·노드 예산을 적용한다. 제한 초과와 파싱 오류는 미확인으로 처리한다. 검사는 공유 정책의 패턴을 따르며 전체 비밀정보 탐지를 보장하지 않는다. Worktree 변경 후보는 파일당 512 KiB 이하의 엄격한 UTF-8 또는 BOM이 있는 UTF-16 텍스트를 검사한다. 미지원 바이너리·인코딩, 읽기 오류, 상한 초과는 unverified_content에 경로와 이유를 기록하고 GIT_INSPECTION_FAILED로 반영을 보류한다.

토론은 세션·라운드·모델·입력 및 승인 자료 범위의 지문으로 턴 중복을 판정한다. 이미 예약한 요청은 기존 턴을 다시 실행하지 않는다. 모델 사전 검사 실패는 턴·감사 이벤트·Dot turn_failures에 같은 구조로 기록한다. 값이 null이면 해당 시도·기동 근거가 미확인이다. 메타데이터 프로세스, 모델 워커, 파이프 쓰기, 실제 서비스 수신과 호출 예산 예약·사용은 각각의 근거에 따라 표시한다.

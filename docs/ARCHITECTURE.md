# 아키텍처

## 세 가지 대안

| 방식 | 장점 | 비용과 한계 |
|---|---|---|
| A · AGENTS.md | 구현 부담이 낮고 저장소별 업무 지침·승인 조건을 설명하기 쉽다. | 문서 지침만으로 타임아웃, 호출 상한, 하위 프로세스와 데이터 경계를 집행하기 어렵다. |
| B · Skill + PowerShell | 공통 절차를 재사용하고 호출·오류·예산을 코드로 검증할 수 있다. | 경로, 인코딩, 프로세스 관리, CLI 플래그 차이를 Windows·PowerShell 조합별로 시험해야 한다. |
| C · 로컬 MCP | 규격화된 도구로 여러 클라이언트에 상태·호출 기능을 제공하기 쉽다. | 서버 구현·등록, 버전 관리, 권한과 상태 관리에 초기 비용이 든다. |

초기에는 A+B를 사용한다. 프로그램을 대체하거나 별도 모델 API를 연결할 필요가 없고, 실행기를 먼저 검증해 향후 C와 대시보드에서 재사용할 수 있다. [Codex 프로젝트 지침](https://learn.chatgpt.com/docs/agent-configuration/agents-md), [Codex Skills](https://learn.chatgpt.com/docs/build-skills), [Codex MCP](https://learn.chatgpt.com/docs/extend/mcp)

## 책임과 흐름

```text
사용자 → [향후 Dot 총괄] → Codex / GPT / 공통 Skill → 모드·역할·자료·승인 확인
           ↓
     PowerShell 실행기 → 공식 agy → 독립 Gemini / Claude 에이전트
           ↓
     결과·상태 이벤트 → Codex 독립 검증 → 한국어 보고
```

- **판단 계층** — Codex 슈퍼바이저가 프로젝트 활성화, 권한 모드(`Advisory`, `Review`, `Developer`), 승인 범위를 읽고 Solo·Duo·Team·Red Team·Auto를 선택한다. Gemini·Claude 역할과 `owned_paths`는 프로젝트·작업마다 교체할 수 있다. `Developer` 모드에서는 참가자 간 `owned_paths` 중복과 `protected_paths` 침범을 계획 단계에서 차단한다.
- **실행 계층** — 공식 바이너리 경로·Google LLC 서명, CLI 업데이트 해시 자동 갱신, 허용 모델, 입력·예산·권한을 검증한다. `Advisory`는 빈 임시 폴더 + `strict`/`text-only`, `Review`는 읽기 전용 Worktree/폴더 + `write/command/net/mcp deny`, `Developer`는 워커별 Git Worktree + `agy-dev-session.json`(`accept-edits`/`request-review`, Worktree·임시 폴더 `write_file`·일반 명령·확장 `allow`, 치명적 시스템 삭제·시스템 경로 `deny`, 과금 금지)으로 실행한다.
- **결과 및 Scope Gate 계층** — 표준 출력 `stream-json`, 표준 오류, 종료 코드를 분리하고 `tool_calls`와 권한 알림을 수집한다. `Review`/`Developer` 실행 후에는 `Worktree.ps1`의 `Inspect-WorkerChanges`가 `owned_paths`, `protected_paths`, Worktree 외부 메인 저장소 변경, Git 메타데이터(`HEAD`/로컬 config/hooks), `~/.gemini/antigravity-cli/settings.json` 해시, 변경 파일 시크릿을 검증하고 `%LOCALAPPDATA%\CodexMultiAI\runs\<job_id>\run.json`에 감사 기록을 남긴다. [Antigravity headless 및 결과 형식](https://antigravity.google/docs/cli/headless/)
- **보고 계층** — Codex가 일치점·충돌·변경 diff·테스트 결과를 직접 검증한다. `scope_violation`이나 `secret_blocked`가 발생한 Worktree는 자동 반영하지 않고 보존해 Codex와 사용자가 검토·선별할 수 있게 한다.

프로젝트 설정 파일이 없거나 기능이 꺼져 있으면 Solo로 처리한다. 기능을 켠 프로젝트에서 Auto를 기본으로 한다. 공통 Skill은 절차, 프로젝트 `AGENTS.md`와 전용 설정은 허용 자료, 모델군, 예산을 정한다. 프로젝트 설정은 임의 실행 경로·명령을 받지 않는다. 정책 충돌 시 더 제한적인 승인·보안 범위를 적용한다. 초기 Skill은 명시적 호출로 검증한 뒤 승인된 프로젝트에서 자연어 진입을 지원한다. GPT 추론 수준은 앱에서 수동 전환하고, 자동 전환은 별도 검증한다. [앱 모델 선택](https://learn.chatgpt.com/docs/models?surface=app)

## 모델 및 공통 계약

PC별 승인 실행 경로, 표준 설치 위치, PATH 후보 순으로 검사한다. 서명이 유효한 공식 바이너리만 사용한다. 초기 우선순위는 `gemini-4-neon-xhigh`, `claude-opus-5-5-high`다. `agy models`의 현재 계정 목록과 승인된 후보를 대조한다. 대체는 사용자에게 알리고 사전 승인 범위 안에서만 진행한다. 요청한 모델과 공급자가 보고한 실행 모델은 별도 필드다.

| 메시지 | 필드 |
|---|---|
| 요청 | `schema_version`, `job_id`, `project_id`, `mode`, `participants`, `approved_input_scope`, `approval_ref`, `call_budget`, `timeout_seconds` |
| 호출 결과 | `call_id`, `round`, `role`, `requested_model`, `reported_model`, `status`, `response`, `elapsed_ms`, `exit_code`, `error` |
| 이벤트 | `seq`, `event_type`, `job_id`, `call_id`, `timestamp_utc`, `source`, `payload` |

상태는 승인 대기, 실행 중, 일시 정지, 완료, 부분 완료, 실패, 중단으로 구분한다. 시도 시작 전에 한도를 차감해 동시 호출의 예산 초과를 막는다. 인증·할당량·모델 미지원에는 재시도하지 않는다. 일반 토론의 기본 재시도는 0회이며, 별도로 허용된 일시적 오류의 경우 작업 전체에서 최대 1회만 재시도한다. 전송 여부가 모호한 타임아웃은 자동 재호출하지 않는다. 종료 시 하위 프로세스 트리의 종료를 점검하고, 복구 시 완료된 `call_id`는 재실행하지 않는다.

실행은 승인된 프로젝트 해시·Git 기준, 에이전트 정의, 세션 템플릿을 고정한다. 실행 중 워커별 경로 제한을 파생한 최종 설정의 해시를 기록한다. 모델 상태와 오류, 도구 결과, Scope Gate 상태를 별도로 반환한다. 공통 격리·정책 실패에서 대기 워커를 막고 Job Object의 중단 확인 결과를 기록한다. 개별 모델 오류와 한도는 독립 작업 진행을 막지 않는다.

## 라운드와 실시간 표시

첫 라운드에서 GPT 의견을 외부 결과 열람 전에 기록하고, 외부 모델의 독립 세션에도 상대 의견을 넣지 않는다. 이후 라운드에는 실제 이전 발언을 발언 ID와 함께 인용 데이터로 전달한다. 기본 3라운드, 외부 호출 합산 6회다. 추가 라운드·호출은 각각 예산 검사를 통과해야 한다. 모드별 목표와 발언 기록은 [요구사항](REQUIREMENTS.md)을 따른다.

Codex 앱의 첫 구현은 발언 완료 단위 표시와 라운드 경계 개입이다. 앱 채팅 메시지와 실행 중인 프로세스의 취소 연결, 토큰 단위 표시, 자동 추론 전환은 미검증이다. 별도 대시보드는 동일 이벤트를 구독하고 사용자 제어 명령을 실행 계층에 전달한다. 현재 호출은 전송 당시 입력을 유지하며 주제·참가자 변경은 다음 호출부터 적용한다.

## 확장 경계

- **MCP** — 로컬 STDIO 도구에 작업 시작, 상태 조회, 취소를 노출한다. 기존 실행기와 JSON 계약을 사용한다. 도구 입력에 임의 명령이나 파일 경로를 받지 않는다.
- **대시보드** — 로컬 이벤트 스트림에서 발언·시간·호출 상태를 표시하고 일시 정지, 재개, 취소, 질문, 참가자·주제·라운드 변경을 제공한다. 승인과 예산은 실행 계층에서 확인한다.
- **Dot** — 목표·우선순위·장기 상태를 관리한다. 별도 작업 ID와 승인 범위를 가진 요청을 Codex에 전달하고 정제한 상태와 결과를 받는다. 공식적으로 지원되는 연결 PC와 채팅 흐름을 별도 검증한다. 여러 PC의 동시 수정은 분산 잠금 검증 전까지 지정한 한 PC에서만 허용한다. [Dot 작업과 메모리](https://learn.chatgpt.com/docs/dots/tasks-and-memory), [Dot PC 연결](https://learn.chatgpt.com/docs/dots/computers-and-apps)

## 이벤트 기반 실행 엔진 (Phase 1)

PowerShell은 승인, 실행 큐, 작업 상태와 Scope Gate를 관리한다. WorkerEvents.cs는 모든 워커의 프로세스 종료와 출력 스트림 종료를 따로 관찰한다. 먼저 완료된 워커의 결과부터 처리한다. 실행기나 읽기 전용 정책에서 공통 격리 오류가 확인되면 이벤트 버스가 즉시 신규 시작과 프롬프트 전송을 막는 신호를 설정하고, 관련 Job의 종료를 병렬 요청한다. 로그 쓰기와 Git 검사는 이 요청을 기다리게 하지 않는다. 실행 완료 기록은 잠정이며, 공통 오류가 발생하면 기존 반영 후보도 철회한다. 모델별 QUOTA, 일반 오류 및 타임아웃은 독립 작업을 중단시키지 않는다.

프로젝트 정책, Worktree, Windows Job Object, Git 검사와 기존 Plan 해시는 유지한다. Worktree와 Scope Gate는 OS 격리를 제공하지 않는다. 이미 전송 중인 입력, 외부 변경이나 전송은 이벤트 중단으로 되돌릴 수 없다. 전체 종료 확인이 불가능한 워커는 stop_unconfirmed로 기록한다. 현재 취소는 내부 공통 오류를 처리하며, 사용자·Dot의 원격 취소 제어는 후속 단계다.

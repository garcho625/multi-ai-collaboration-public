# GPT·Gemini·Claude 멀티 AI 협업

Windows의 Codex 앱에서 개발을 계획하고 구현하며, 필요에 따라 공식 Google Antigravity CLI를 통해 Gemini와 Claude에 독립적인 분석과 검토를 위임하는 협업 환경이다. 목표는 사용자 요청 한 번으로 필요한 모델만 호출하고, 실제 응답을 수집해 Codex가 검증·종합하는 것이다. 공통 절차와 PC별 설정을 분리해 여러 프로젝트와 Windows 10·11 PC에서 재사용한다.

Codex는 ChatGPT Plus 환경의 주력 개발자와 조정자다. Google AI Pro 환경의 Gemini는 설계와 대안 분석, Claude는 독립 검증과 방어적 코드 리뷰를 기본으로 맡는다. 역할은 작업에 맞게 변경할 수 있다.

## 현재 상태

| 확인 범위 | 결과 |
|---|---|
| 초기 연결 실측 | Codex에서 서명이 유효한 공식 Antigravity CLI 1.5.25를 직접 호출했다. 확인한 모델 20개 중 Gemini 4 Neon (XHigh)과 Claude Opus 5.5 (High)에 같은 문제를 요청해 응답을 비교·검산했다. [연결 시험 기록](docs/CONNECTION_TEST.md) |
| 구현 완료 | Phase 1 이벤트 기반 실행 엔진, Phase 2 다중 라운드 토론, Phase 3 웅이(Dot) 로컬 관리 인터페이스를 구현했다. 통합 안정화 버전에서 아래 검증을 마쳤다. [로드맵](docs/ROADMAP.md) |
| 합성 입력으로 실제 모델 호출 | Duo · Debate · Advisory로 대기열 우선순위를 2라운드 토론했다. 1라운드에서는 각각 독립적으로 발언했고, 2라운드에서는 양측이 상대의 1라운드 원본 발언을 참조했다. Codex가 자신의 GPT 발언을 등록하고 마지막에 합의점과 이견을 종합했다. Gemini 2회, Claude 0회, 재시도 0회였으며 추가 크레딧 사용을 껐다. [토론 사용법](skill/multi-ai-collab/references/discussion.md) |
| 기존 Codex 채팅 경유 Dot 위임 | 합성 프로젝트의 정상 완료, 상태 조회, 결과 회수, 동일 요청 ID의 중복 방지, 실행 중 중단과 로컬 워커의 종료를 확인했다. 이 위임 시험의 외부 워커 호출은 0회였다. [Dot 사용법](skill/multi-ai-collab/references/dot.md) |
| 합성 통합 회귀 및 설치 검증 | Windows PowerShell 5.1.26100.8875와 PowerShell 7.6.9에서 각각 276/276 통과했다. 저장소 원본·설치본·매니페스트의 설치 대상 24개 파일 SHA-256이 모두 일치했다. [검증 범위](docs/ROADMAP.md#phase-13-통합-검증과-확정) |
| 실제 프로젝트 미검증 | 최신 설치본의 `Review`·`Developer`가 실제 프로젝트 자료를 읽거나 수정하는 경로와 공식 Dot의 지정 PC 직접 연결(`unverified`)은 별도 검증이 필요하다. 초기 MVP의 `Review`·`Developer` 실측은 임시 Git 저장소를 사용했다. [초기 MVP 실측](docs/MVP.md) |

## 처음 적용

**첫 적용은 로컬 Solo로 시작한다.** Duo Advisory는 사용자가 전송을 승인한 민감정보 없는 합성 입력으로 한정한다.

1. 새 프로젝트를 Codex에서 열고 루트의 `AGENTS.md`와 작업 범위를 확인한다. 새 PC에서는 승인된 개발 버전의 설치본과 전용 PC 설정을 확인한다. 첫 작업은 프로젝트의 `.codex/multi-ai.json`이 없거나 `enabled: false`인 상태에서 진행할 수 있다. [설치와 확인](docs/MVP.md#준비-및-설치) · [PC 인계](docs/HANDOFF.md)
2. 작은 읽기 전용 작업을 맡긴다. Codex 채팅에 예를 들어 “Solo 모드로 이 프로젝트의 README만 읽고, 새 개발자가 처음 실행할 명령을 세 줄로 정리해 줘. 파일 수정 없이 진행해 줘.”라고 요청한다. 이 단계에서는 Antigravity 호출이 0회다.
3. 합성 입력으로 Duo를 시험하기로 했다면 별도의 합성 프로젝트에서 승인된 `.codex/multi-ai.json`에 Gemini를 허용하고 `enabled: true`로 설정한다. [샘플 요청](samples/triage/request.example.json)을 바탕으로 새 `job_id`, 프로젝트와 같은 `project_id`, `mode` 값 `Duo`, `permission_mode` 값 `Advisory`, `approved_input_scope` 값 `synthetic`, `call_budget` 값 `1`, `retry` 값 `false`로 계획을 만든다. 전송할 합성 문장은 `input`에 넣는다. [지원되는 Plan 명령](docs/MVP.md#준비-및-설치)
4. 외부 호출이 없는 `Plan`에서 대상 모델, 정확한 전송 원문, 프로젝트와 권한, 호출·재시도 한도를 확인한다. 구독 할당량과 추가 크레딧 차단 설정은 별도로 확인한다. 사용자가 해당 작업 ID와 계획 SHA-256의 자료 및 실행 범위를 승인한 뒤에만 `Execute`로 넘긴다. 다음 토론 라운드에서 인용할 원문이나 모델이 바뀌면 새 계획을 검토하고 승인받는다. [승인 계약](skill/multi-ai-collab/references/contracts.md) · [토론 실행과 중단](skill/multi-ai-collab/references/discussion.md)

## 협업 모드와 권한

Codex가 작업을 분배하고 결과를 종합한다. 협업 모드는 **참여 모델**, 권한 모드는 **워커의 자료·도구 접근 범위**, 토론 방식은 **발언 진행 규칙**을 정한다.

| 협업 모드 | 언제 쓰는가 | 기본 참여와 외부 모델 |
|---|---|---|
| Solo | 첫 적용, 작은 변경, 로컬 확인 | GPT(Codex)만 참여. Gemini·Claude 0회. 설정이 없거나 비활성인 프로젝트도 Solo로 계획한다. |
| Duo | 설계 대안, 공동 개발, GPT·Gemini 토론 | GPT + Gemini. 명시적 Duo에 Claude를 포함하는 프로젝트·요청 재정의는 계획에서 거부한다. Dot 후속 요청에서 모드를 생략하면 부모의 확정 모드를 승계한다. 모드를 명시적으로 바꾸면 새 계획으로 승인받는다. |
| Team | 설계·개발과 독립 검토가 함께 필요한 작업 | GPT + Gemini + Claude. 두 외부 모델을 포함하는 일반 실행에는 최소 두 번의 호출 예산이 필요하다. 토론에서는 승인된 턴으로 Claude를 선별 참여시킬 수 있다. |
| Red Team | 위험, 실패 조건, 독립 리뷰 | GPT + Claude가 기본이다. Claude 미참여나 할당량 소진은 독립 검증 미완료로 남긴다. |
| Auto | 작업 성격을 기준으로 참여 모델을 정할 때 | 단순·일반 위험은 Solo, 일반적인 복합 설계·개발은 주로 Gemini, 보안 작업이나 고위험 리뷰·테스트는 권한 모드 등에 따라 Claude를 선별한다. 실행 전에 계획의 최종 모델 목록을 확인한다. |

- **Advisory**는 합성 텍스트를 전달하는 방식이다. **Review**는 승인된 Git Worktree에서 읽기 전용 검토에 사용한다. **Developer**는 독립 Worktree와 지정된 `owned_paths`에서 수정·테스트·빌드를 수행한다. Claude의 Developer 참여는 요청에서 명시적으로 허용하고 계획을 승인해야 한다. Worktree는 Git 작업 공간을 분리하고 Scope Gate는 변경을 사후 확인한다. OS 수준 격리와 이미 전송된 데이터의 회수는 보장 범위 밖이다. [보안 정책](docs/SECURITY.md)
- 일반 실행 예산은 요청과 프로젝트의 허용 한도 중 낮은 값으로 제한되며, 현재 단일 계획의 공통 상한은 3회다. 토론 기본값은 최대 3라운드·외부 호출 6회이며 각 외부 턴도 개별 계획 승인을 받는다. 승인된 재시도도 예산에 포함된다. [모델 선택 정책](skill/multi-ai-collab/scripts/Policy.ps1) · [Dot 요청 계약](skill/multi-ai-collab/references/dot.md)

| 문서 | 내용 |
|---|---|
| [AGENTS.md](AGENTS.md) | Codex 개발 지침과 승인 범위 |
| [요구사항](docs/REQUIREMENTS.md) | 기능, 운영, 비용, 토론, 확장 요구사항 |
| [아키텍처](docs/ARCHITECTURE.md) | 대안 비교, 실행 흐름, 공통 인터페이스 |
| [연결 테스트](docs/CONNECTION_TEST.md) | 실측 결과와 검증 범위 |
| [보안](docs/SECURITY.md) | 실행 권한, 격리, 민감정보와 로그 |
| [로드맵](docs/ROADMAP.md) | 구현 및 실측 범위, 통합 오류 목록, 후속 검증 |
| [구현 승인서](docs/IMPLEMENTATION_APPROVAL.md) | 최소 기능 변경 범위와 별도 승인 조건 |
| [인계 절차](docs/HANDOFF.md) | 복제, PC 점검, 연동 재검증, 작업 재개 |

## AI 회의실 · 모델과 추론 강도 선택

[AI 회의실 사용 안내](docs/AI-ROOM.md)를 참고하세요. [설정 화면](ui/ai-room/index.html)은 저장소를 내려받아 브라우저에서 열 수 있습니다. 모드 → 모델 이름 → 추론 강도 → 최종 확인 순으로 설정하며, 화면 자체에서 AI를 실행하거나 연결하지 않습니다.

## 개발일지와 기여

[개발일지](docs/DEVELOPMENT_LOG.md)에서 초기 연결 시험부터 AI 회의실까지의 구현, 실측 근거, 미검증 범위를 확인할 수 있습니다.

GitHub에서 이 저장소를 포크하고, 포크에서 작업 브랜치를 만들어 변경을 커밋한 뒤 이 저장소의 기본 브랜치로 Pull Request를 열어 주세요. 재현 방법, 변경 이유, 확인한 결과를 적고 시험에는 합성 자료를 사용해 주세요. 인증정보, PC 전용 설정, 실제 모델 원문이나 실행 로그는 올리지 마세요. 제안 내용은 관리자가 검토한 뒤 반영합니다.

# 최소 기능 버전 설치와 검증

## 현재 사용할 수 있는 범위

`feat/mvp-foundation`은 공통 Skill, `Advisory`·`Review`·`Developer` 3개 권한 모드, 승인·예산 검증, Git Worktree 격리 및 사후 `Scope Gate`, PC별 설정/동기화 도구(`Install`/`Sync`/`Verify`/`Remove`) 및 독립 샘플(`samples/triage`, `samples/autonomous-dev`)을 포함한다. 프로젝트 설정이 없거나 비활성(`enabled: false`)이면 Solo로 동작한다.

2026-12-09에 Windows 11(빌드 26200)의 공식 Antigravity CLI 1.5.26에서 세 권한 모드와 권한 경계를 실측했다.
- **`Advisory`(텍스트 전용)**: `init.tools`는 정적 도구 카탈로그(60개)를 출력하지만 모델에는 파일·셸·웹·브라우저 도구가 미제공됨을 확인했다. 병렬 Team 호출에서 `gemini-4-neon-xhigh`(46.7초)과 `claude-opus-5-5-high`(12.1초) 모두 `completed`(`step_types: user_input, agent_response`)를 확인했다.
- **`Review`(읽기 전용)**: 임시 Git 저장소에서 `gemini-4-neon-xhigh`(26.1초)로 `read_file` 2회·변경 파일 0개·`scope_passed: true`를 확인하고 읽기용 임시 Worktree가 자동 정리됨을 확인했다.
- **`Developer`(자율 개발)**: 임시 Git 저장소에서 `gemini-4-neon-xhigh`(61.7초)이 독립 Worktree에서 `src/math_utils.ps1`을 생성·검증(`Add-Numbers 2 3 == 5`)했고 `scope_gate`(`in_scope_files: [src/math_utils.ps1]`, `out_of_scope_files: []`, `git_metadata_violations: []`, `system_config_changed: false`, `apply_eligible: true`) 및 로컬 감사 로그 저장을 확인했다. *(동시 실행한 `claude-opus-5-5-high`는 계정 할당량 소진으로 `QUOTA` 오류 코드로 정확히 분류됐다.)*
- **권한 집행 범위 실측**: `toolPermission: "always-proceed"`는 `ask` 규칙까지 자동 승인하고 `deny`만 차단한다. `toolPermission: "request-review"` + `allow(*)` + `ask`/`deny` 조합에서는 일반 명령·일반 파일 생성·삭제가 무승인 실행되면서 치명적 시스템 삭제(`Remove-Item 'C:\Windows\Temp\...'`)와 `deny` 규칙(`Clear-Disk`)이 실제로 차단됐다. 단, `command(*)` 허용 및 OS 샌드박스 해제 상태에서는 셸 명령(`Set-Content`)으로 Worktree 바깥 경로 쓰기가 가능하므로, 비관리자 계정 실행 + Worktree 분리 + 사후 `Scope Gate`를 함께 사용한다. 전날 1.5.25의 연결 실측은 [연결 테스트](CONNECTION_TEST.md)에 있다. [공식 스트림 도구 목록](https://antigravity.google/docs/cli/headless/), [공식 에이전트 도구 설정](https://antigravity.google/docs/build-plugins/)

## 준비 및 설치

1. 승인된 브랜치가 포함된 복제본을 Windows Codex에서 연다. 구현 브랜치를 아직 원격에 푸시하지 않았다면 승인된 전달 방법으로 브랜치를 가져온다.
2. [인계 문서](HANDOFF.md)의 CLI 경로와 서명, Windows 패치, PowerShell 확인 절차를 따른다. 인증은 PC별 기존 Google AI Pro 로그인을 사용한다. 승인된 샘플 폴더를 독립 폴더에 복사하고 Git을 초기화한 뒤 테스트용 첫 커밋을 준비한다. 그 폴더를 프로젝트 루트로 지정한다.
3. PowerShell 7에서 복제본 루트의 아래 명령을 실행한다. 공식 바이너리가 기본 위치 밖에 있을 때만 서명을 확인한 경로를 `-AgyPath`로 지정한다.

```powershell
& .\tools\Manage-Mvp.ps1 -Action Install
& .\tools\Manage-Mvp.ps1 -Action Verify
```

설치 대상은 `%USERPROFILE%\.agents\skills\multi-ai-collab`과 `%LOCALAPPDATA%\CodexMultiAI`다. 전용 `machine.json`은 해당 바이너리의 경로와 SHA-256 및 사용할 호스트를 기록한다. 호스트 선택 기본값은 PowerShell 7이다. 5.1 경로를 시험할 때는 설치 시 `-PreferredShell WindowsPowerShell51`을 명시한다. 기존 설치나 경로 충돌이 있으면 중지한다. Codex 앱의 새 채팅에서 `$multi-ai-collab`을 선택하거나, 아래처럼 저장소의 실행기를 직접 사용할 수 있다.

```powershell
$runner = Join-Path (Get-Location) 'skill\multi-ai-collab\scripts\Invoke-Agy.ps1'
$sample = Join-Path (Get-Location) 'samples\triage'
& $runner -Action Plan -ProjectRoot $sample -RequestPath (Join-Path $sample 'request.example.json')
```

샘플은 기본적으로 Solo 계획을 반환한다. 활성화를 시험할 때는 별도 사본의 `.codex/multi-ai.json`에서 `enabled`를 `true`로 바꾸고 예제 요청의 작업 UUID를 새로 만든다. JSON 계약, 승인 파일, 실행 경계는 [호출 계약](../skill/multi-ai-collab/references/contracts.md)을 따른다. 공식 CLI의 온라인 모델 목록 조회와 모델 호출은 명시적으로 승인된 실행 흐름에서 수행한다. 시험을 반복해도 승인 파일과 사용 처리 기록을 임의 재사용하지 않는다.

## 테스트와 원상 복구

모의 및 로컬 Worktree/Scope Gate 테스트는 `& .\tests\Test-Mvp.ps1`로 실행한다. Windows 11의 PowerShell 7.6.9와 Windows PowerShell 5.1.26100.8875에서 각각 **68개 검증**을 통과했다. 기존 40개 모의 테스트 외에 `Advisory`/`Review`/`Developer` 라우팅, `owned_paths` 중복·보호 경로·경로 탈출 차단, 전역 커스터마이징 비차단 경고, 실제 임시 Git Worktree의 범위 내·외 수정·시크릿 삽입·외부 저장소 변경·Git 메타데이터 변경 감지를 확인했다. 설치본 동기화는 `& .\tools\Manage-Mvp.ps1 -Action Sync`와 `-Action Verify`로 확인했으며, PowerShell 5.1의 `Invoke-Agy.ps1 -Action Check`도 `SHELL_HOST_DIFFERS` 경고와 함께 통과함을 확인했다. Windows 10 실기기 및 두 번째 PC 설치는 미검증이다.

프로젝트에서 `enabled`를 끄면 Solo로 되돌아간다. 제거가 필요할 때 `& .\tools\Manage-Mvp.ps1 -Action Remove -WhatIf`로 대상부터 확인하고, 원하는 경우 `-WhatIf`를 빼서 관리 대상 Skill과 전용 설정만 제거한다. 설치 후 변경된 Skill은 삭제 대신 중지한다. 새 채팅에서 Skill 목록을 다시 확인한다. 사용 처리한 승인 기록과 예상 밖 런타임 파일은 로컬에 남겨 검사할 수 있다. 원격 저장소나 기존 프로젝트는 이 설치 도구의 작업 대상이 아니다.


## 독립 검증 후 수정

- Developer와 Review는 승인된 Git 커밋의 검증된 Worktree에서 실행한다. 프로젝트의 변경 작업은 명시적으로 범위를 나누고, 별도 Worktree 준비 실패 시 정지한다. 미커밋 원본은 워커 입력에 자동 복사하지 않는다.
- 개발 세션과 감사 기록은 작업 ID로 찾을 수 있다. Git 검사 실패나 범위 위반은 반영 보류이며, 실패한 워커의 로컬 Worktree를 검토한 뒤 수동으로 정리한다. 반영은 Codex/사용자의 별도 검토 단계다.
- Skill 업데이트는 동일 볼륨의 임시 패키지를 해시 검증한 뒤 교체한다. 처리 가능한 교체 오류는 기존 설치로 되돌린다. 프로세스 강제 종료로 동기화가 끊긴 경우 쓰기를 중지하고 같은 ID를 가진 Skill 디렉터리의 .backup과 PC 설정·매니페스트의 .bak를 함께 확인한다. 설치본과 매니페스트의 해시 일치를 검증한 뒤 Sync를 다시 실행한다.
- 전역 Antigravity 설정은 [병합 후보 생성·복구](AGY_SETTINGS.md)를 참고한다. Skill 실행을 위해 전역 후보를 적용할 필요는 없다.


### 최종 P1 반영

최신 승인 계획은 정책 내용과 기준 커밋을 고정한다. 도구 거부·실패·미확인과 Scope Gate를 분리해 기록하며, 실제 공통 격리 문제가 있으면 후속 호출을 중단한다. 독립적인 모델 QUOTA나 일반 타임아웃은 해당 작업에서 처리한다. Sync의 교체 실패와 복원 실패는 테스트 전용 패키지에서 재현하고, 강제 종료 시 복구는 별도 검증으로 남긴다.

최종 P1 수정본은 Windows 11의 Windows PowerShell 5.1.26100.8875 및 PowerShell 7.6.9에서 각각 111개 검증을 통과했다. 기존 83개 검증에 회귀 검증 28개를 더했다. 이 페이지 앞부분의 68개 및 실모델 수치는 당시 실행 기록이다. 최신 코드의 공식 모델 실측은 합성 Get-Double 개발과 그 통합 결과에 대한 Claude의 별도 독립 검토로 검증할 예정이다.

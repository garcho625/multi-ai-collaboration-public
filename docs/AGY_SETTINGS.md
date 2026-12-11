# Antigravity 전역 설정 후보

저장소의 후보 생성기는 기존 JSON을 읽고 병합 결과를 표준 출력으로 반환한다. 기존 model, trustedWorkspaces, Allow·Deny와 다른 설정은 보존하고 시스템 변경 Ask 규칙만 추가한다. 산출물 검토는 asks-for-review, 초과 크레딧은 false로 설정한다. Developer와 별개인 일반 CLI 세션에는 accept-edits와 proceed-in-sandbox를 제안한다. 지원되는 샌드박스 안에서 일반 개발 명령은 계속 실행하고, 샌드박스 밖 명령은 기존 허용 규칙이 없으면 검토한다. 지원되지 않는 PC에서는 확인 요청이 늘어날 수 있다.

1. Antigravity 세션을 닫는다. 기존 설정을 읽어 실제 파일에 덮어쓰지 않는 별도의 후보를 만든다.

       $settings = Join-Path $env:USERPROFILE '.gemini/antigravity-cli/settings.json'
       $candidate = & ./tools/New-AgySettingsCandidate.ps1 -SettingsPath $settings
       $candidate | ConvertFrom-Json | Out-Null

2. 기존 파일과 후보를 로컬에서 비교한다. 특히 기존 Allow에 범용 셸·외부 전송·MCP 허용이 있으면 적용 전에 범위를 검토한다. 원본을 새로운 백업 이름으로 복사하고 두 SHA-256이 같은지 확인한다.

       $backup = "$settings.$([guid]::NewGuid().ToString('N')).bak"
       Copy-Item -LiteralPath $settings -Destination $backup
       Get-FileHash -LiteralPath $settings,$backup

3. 사용자가 변경을 승인하고 백업을 검증한 후 후보를 UTF-8로 적용한다. 새 CLI 세션에서 모델과 신뢰 경로, 일반 테스트, 샌드박스 밖 승인 동작, 크레딧 설정을 확인한다. 회귀가 있으면 세션을 닫고 기록한 백업을 원래 설정에 복원한 뒤 다시 시작한다. 후보와 백업에는 개인 설정이 들어 있으므로 커밋하지 않는다.

       [IO.File]::WriteAllText($settings, ($candidate -join [Environment]::NewLine), [Text.UTF8Encoding]::new($false))
       # Restore, only if explicitly chosen:
       # Copy-Item -LiteralPath $backup -Destination $settings -Force

Deny가 Ask보다, Ask가 Allow보다 우선한다. 헤드리스에서 Ask 승인이 없으면 해당 동작이 거부될 수 있으며 프로세스 종료 코드만으로는 허용 여부를 판정할 수 없다. 시스템 변경 명령의 패턴 목록에는 모든 간접 실행 방식과 도구를 열거할 수 없다. 실행 계정·샌드박스·네트워크 정책이 실제 경계다. multi-ai-collab은 모드별 세션 설정을 전달하고 이 전역 후보의 적용을 요구하지 않는다. [권한](https://antigravity.google/docs/permissions/?tab=cli), [CLI 설정](https://antigravity.google/docs/cli/reference/)

# Codex → Antigravity CLI 연결 실측

## 시험 조건

2026-12-08에 한 대의 Windows PC에서 Codex PowerShell을 통해 공식 Antigravity CLI를 검증했다. 이후 같은 Codex 실행 환경의 읽기 전용 조사에서 Windows 11 Pro 빌드 26200, PowerShell 7.6.9, Codex CLI 0.174.0을 확인했다. Windows PowerShell 5.1은 시작만 확인했다.

- `Get-Command agy`에서는 조회되지 않았다. `%LOCALAPPDATA%\agy\bin\agy.exe`를 직접 지정했다.
- Authenticode 서명은 `Valid`, 게시자는 Google LLC였다. CLI 버전은 1.5.25였다.
- `agy models`가 2.74초 만에 종료 코드 0으로 완료됐고 모델 식별자 20개를 출력했다.
- 각 모델은 한 번만 순차 호출했다. 기존 Google AI Pro 로그인 상태를 이용했다. 별도 API나 추가 인증·권한 승인 요청은 없었다.
- 프로젝트와 분리된 빈 임시 작업 폴더를 사용했으며 완료 후 제거했다. 모델에는 제공한 합성 문제만 풀고 도구를 쓰지 말라고 명시했다. 관찰한 스트림 단계 유형은 `user_input`과 `agent_response`였다.

실제 사용한 인수 형태는 아래와 같다. 자리표시자에는 모델 식별자와 합성 프롬프트를 넣는다.

```powershell
$agyExe = Join-Path $env:LOCALAPPDATA 'agy\bin\agy.exe'
& $agyExe models
& $agyExe --disable-slash-commands --model $model --output-format stream-json --print-timeout 90s --print $prompt
```

## 실제 응답과 실행 시간

| 모델 | 요청 식별자 | CLI 상태 / 종료 코드 | 전체 실행 | CLI 보고 시간 | 오류 |
|---|---|---|---:|---:|---|
| Gemini 4 Neon (XHigh) | `gemini-4-neon-xhigh` | `SUCCESS` / 0 | 59.17초 | 53.82초 | 오류 필드 비어 있음, 표준 오류 0줄 |
| Claude Opus 5.5 (High) | `claude-opus-5-5-high` | `SUCCESS` / 0 | 10.47초 | 6.82초 | 오류 필드 비어 있음, 표준 오류 0줄 |

전체 실행 시간은 Codex 호출 시작부터 프로세스 종료까지의 경과 시간이다. 두 응답 모두 최종 `result` 이벤트에서 실제 응답 텍스트를 수신했으며, CLI가 보고한 대화 턴은 모델별 1회였다. 공급자 내부 재시도와 서버 측 실제 모델 라우팅은 이 결과로 별도 검증하지 않았다.

### 동일 문제와 비교

긴급 사례는 운영의 10%다. A는 테스트 긴급 100건 중 80건을 맞히고 비긴급 100건 중 10건을 긴급으로 오분류했다. B는 각각 90건과 25건이었다. 긴급 누락 비용은 20, 비긴급 오경보 비용은 1이다. 두 모델에 운영 1,000건의 기준별 기대 비용, 더 저렴한 기준, 손익분기 누락 비용과 가정 또는 한계를 물었다.

- **Gemini 실제 답변 요지** — A는 490, B는 425. B가 65 절감하며 손익분기 비용은 13.5다. 테스트 오류율이 운영에도 적용된다는 가정을 밝혔다.
- **Claude 실제 답변 요지** — 결과가 같았다. 누락 비용이 13.5보다 낮으면 A, 높으면 B가 유리하고 범주별 표본 100건에서 추정한 오류율의 불확실성 때문에 비용과 손익분기점이 달라질 수 있다고 덧붙였다.
- **Codex 독립 검산** — 긴급 100건, 비긴급 900건으로 A는 `20 × 20 + 90 = 490`, B는 `10 × 20 + 225 = 425`다. `20c + 90 = 10c + 225`를 풀면 `c = 13.5`다.

## 검증 범위

실측은 CLI 발견, 모델 목록 조회, 단일 프롬프트 비대화형 호출, 실제 응답 수신, 비교와 검산을 확인했다. 표의 실행 시간은 모델별 첫 1회 측정값이다. 권한 격리, PowerShell 5.1의 실제 호출, Windows 10, 병렬·취소·복구, 자동 분배, 다중 라운드 토론, 대시보드·MCP·Dot은 추가 구현 또는 검증이 필요하다. 원본 도구 로그와 계정 식별자는 이 문서에 포함하지 않았다. [Google 모델 선택](https://antigravity.google/docs/models/), [Google CLI 명령](https://antigravity.google/docs/cli/reference/), [Google 비대화형 실행](https://antigravity.google/docs/cli/headless/)

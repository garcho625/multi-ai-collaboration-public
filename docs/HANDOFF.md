# 다른 PC에서 작업 이어가기

## 1. 비공개 저장소 복제

대상 PC에서 Git을 사용할 수 있는지 확인하고, 이 저장소에 접근 권한이 있는 GitHub 계정으로 표준 인증을 완료한다. 계정 토큰이나 암호를 URL에 넣지 않는다. 아래의 주소에는 현재 저장소의 **Code → HTTPS**에서 복사한 주소를 사용한다.

```powershell
$cloneUrl = '<GitHub Code 메뉴에서 복사한 HTTPS 주소>'
$target = Join-Path $env:USERPROFILE 'Documents\GitHub\multi-ai-collaboration'
# 대상 폴더의 부모가 있는지 확인하고 기존 폴더와 충돌하면 새 위치를 정한다.
git clone --branch main -- $cloneUrl $target
git -C $target status --short --branch
git -C $target log -1 --format='%h %s'
git -C $target remote -v
```

Codex 앱에서 새로 복제한 폴더만 열고 `README.md`와 `AGENTS.md`를 확인한다. 순서대로 [실측 기록](CONNECTION_TEST.md), [요구사항](REQUIREMENTS.md), [아키텍처](ARCHITECTURE.md), [보안](SECURITY.md), [구현 승인서](IMPLEMENTATION_APPROVAL.md)를 읽고 [로드맵](ROADMAP.md)의 다음 미완료 단계를 확인한다. [GitHub 저장소 복제 안내](https://docs.github.com/en/repositories/creating-and-managing-repositories/cloning-a-repository)

## 2. PC별 읽기 전용 점검

```powershell
Get-CimInstance Win32_OperatingSystem | Select-Object Caption, Version, BuildNumber
$PSVersionTable | Select-Object PSVersion, PSEdition
git --version
Get-Command codex, pwsh, powershell, agy -ErrorAction SilentlyContinue |
  Select-Object Name, CommandType
codex --version
$agyExe = Join-Path $env:LOCALAPPDATA 'agy\bin\agy.exe'
if (-not (Test-Path -LiteralPath $agyExe -PathType Leaf)) {
    throw '기본 위치에 agy가 없습니다. 승인된 실제 경로를 확인하세요.'
}
$agySignature = Get-AuthenticodeSignature -LiteralPath $agyExe
$agySignature | Select-Object Status, @{Name='Publisher'; Expression={$_.SignerCertificate.GetNameInfo([Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false)}}
if ($agySignature.Status -ne 'Valid' -or
    $agySignature.SignerCertificate.GetNameInfo([Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false) -ne 'Google LLC') {
    throw 'Google LLC의 유효한 서명을 확인하지 못했습니다.'
}
& $agyExe --version
& $agyExe --help
& $agyExe models
```

- 실행 파일이 기본 경로에 없으면 `Get-Command agy -All`과 해당 PC의 공식 설치 위치를 확인하고, 서명 검사 후 실제 절대 경로를 사용한다. 이미 로그인된 해당 PC 세션을 쓰고, 로그인 만료 시 정식 대화형 로그인으로 복구한다. 다른 PC 인증 파일을 복사하거나 전체 환경변수를 출력하지 않는다.
- PowerShell 7의 `pwsh`와 Windows PowerShell 5.1의 `powershell.exe`에서 각각 확인한다. 출력의 한글과 공백 경로, 인수 전달과 종료 코드도 두 호스트에서 별도로 검증한다. 실행기 구현 시 JSON·표준 입출력 UTF-8을 명시한다.
- Windows 10과 Windows 11의 에디션·빌드·보안 업데이트를 확인한다. Windows 10은 해당 에디션의 지원 및 ESU 적용을 확인한다. 기능 활성화 기준은 OS 이름이 아니라 실제 격리 성공이다. [Codex Windows 지원](https://learn.chatgpt.com/docs/windows/windows-sandbox), [Microsoft 지원 종료](https://www.microsoft.com/en-us/windows/end-of-support), [PowerShell 인코딩](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_character_encoding), [Antigravity 설치](https://antigravity.google/docs/getting-started/?tab=cli), [Antigravity 샌드박스](https://antigravity.google/docs/sandbox/?tab=cli)

## 3. Codex에서 연결 재검증

연결 재검증에 필요한 외부 호출을 사용자와 확인하고, 실제 프로젝트 자료가 없는 새 임시 폴더에서 진행한다. 아래는 각 모델에 **한 번씩** 동일한 합성 문제를 보내는 수동 예시다. 목록에 식별자가 없거나 도움말이 아래 플래그를 지원하지 않으면 중지하고 실제 후보와 문법을 확인한다. 이전 테스트 성공을 새 PC의 결과로 기록하지 않는다.

```powershell
# 위에서 서명을 확인한 $agyExe를 사용한다.
$models = @('gemini-4-neon-xhigh', 'claude-opus-5-5-high')
$available = @(& $agyExe models 2>$null)
if ($LASTEXITCODE -ne 0) { throw '모델 목록 조회 실패' }
foreach ($model in $models) {
    if (-not ($available | Where-Object { $_ -match ('^' + [regex]::Escape($model) + '\s') })) {
        throw "선택한 모델 식별자가 목록에 없습니다. $model"
    }
}
$prompt = 'Use only this synthetic text. Do not use tools, files, web, or delegation. Of 100 urgent and 100 non-urgent test cases, A catches 80 urgent and flags 10 non-urgent; B catches 90 urgent and flags 25 non-urgent. Production is 10% urgent. Miss cost is 20, false alarm cost is 1. Report costs per 1000, the better rule, the break-even miss cost, and one assumption.'
$testDir = Join-Path ([IO.Path]::GetTempPath()) ('codex-agy-test-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($testDir)
Push-Location -LiteralPath $testDir
try {
    foreach ($model in $models) {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $lines = @(& $agyExe --disable-slash-commands --model $model --output-format stream-json --print-timeout 90s --print $prompt 2>$null)
        $exitCode = $LASTEXITCODE
        $timer.Stop()
        $result = $lines | Where-Object { $_ -like '{*' } | ForEach-Object {
            try { ConvertFrom-Json -InputObject $_ -ErrorAction Stop } catch {}
        } | Where-Object { $_.event -eq 'result' } | Select-Object -Last 1
        $ok = $exitCode -eq 0 -and $result.result.status -eq 'SUCCESS' -and
            -not [string]::IsNullOrWhiteSpace($result.result.response)
        [pscustomobject]@{
            Model = $model
            ExitCode = $exitCode
            Status = $result.result.status
            ElapsedSeconds = [math]::Round($timer.Elapsed.TotalSeconds, 2)
            Received = $ok
            Response = if ($ok) { $result.result.response }
        }
    }
} finally {
    Pop-Location
    try { [IO.Directory]::Delete($testDir, $false) } catch { Write-Warning '임시 폴더 상태를 확인하세요.' }
}
```

Codex가 두 응답을 실제로 수신했는지 확인한다. 합성 문제의 검산값은 A 490, B 425, B가 65 절감, 손익분기 누락 비용 13.5다. 각 모델의 종료 코드, 응답 상태, 시간과 실패 여부를 기록한다. 예시 명령은 인증이나 상세 진단이 채팅에 섞이지 않게 표준 오류를 숨긴다. 실패 원인을 조사할 경우 인증 출력 없이 확인 가능한 상태와 정제된 진단만 보고한다. 임시 작업 폴더를 사용한 연결 실측과 실제 파일·명령·네트워크 차단을 구분해 기록한다. [Antigravity 비대화형 실행](https://antigravity.google/docs/cli/headless/)

## 4. 최소 기능 구현 재개

1. 현재 채팅의 승인과 [구현 승인서](IMPLEMENTATION_APPROVAL.md)를 확인한다. MVP 브랜치에는 [설치 및 검증 절차](MVP.md)가 있다. 실제 외부 호출은 새로운 PC에서도 자료·횟수 승인과 격리 확인을 거친다.
2. 최신 `main`과 깨끗한 작업 상태를 확인하고, 다음 사용자가 승인할 작업 위치·파일·모델 호출 예산·격리 검증 범위를 제시한다. 기존 프로젝트 대신 독립 샘플을 사용한다.
3. 승인 후 [로드맵](ROADMAP.md)의 최소 기능 단계부터 시작한다. High에서 설계와 검증 기준을 확인하고 Medium에서 PowerShell 실행기와 Skill을 구현한 뒤 High에서 모의 오류·합성 자료·실제 호출을 검증한다.
4. PC별 결과를 구분해 보고한다. 다른 PC에서 지원하지 않는 항목은 미검증 또는 사용 불가로 기록한다. 공통 파일만 버전 관리하고 인증, `machine.json`, 로컬 로그는 해당 PC에 둔다.

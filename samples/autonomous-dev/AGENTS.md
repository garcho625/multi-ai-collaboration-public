# 자율 개발 협업 독립 샘플

이 폴더는 기존 개발 프로젝트를 건드리지 않고 `multi-ai-collab`의 `Advisory`, `Review`, `Developer` 모드를 시험하기 위한 독립 샘플입니다.

- 기본 `.codex/multi-ai.json`은 `enabled: false`(Solo) 상태입니다.
- 자율 개발 시험은 이 샘플을 별도 임시 Git 저장소로 복사한 뒤 `enabled: true`로 켜고 새 `job_id`로 실행합니다.
- Codex 슈퍼바이저는 참가자별 `owned_paths`가 겹치지 않게 배정하고, 실행 후 `scope_gate`와 테스트 결과를 확인한 뒤에만 변경을 반영합니다.

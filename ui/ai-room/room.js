'use strict';

const modePeople = Object.freeze({
  Solo: ['gpt'],
  Duo: ['gpt', 'gemini'],
  Team: ['gpt', 'gemini', 'claude'],
  'Red Team': ['gpt', 'claude'],
});
const catalog = Object.freeze({
  gpt: [
    { id: 'gpt-6.2-sol', name: 'GPT-6.2 Sol', levels: ['low', 'medium', 'high'] },
    { id: 'gpt-6.2-astra', name: 'GPT-6.2 Astra', levels: ['low', 'medium', 'high'] },
  ],
  gemini: [
    { id: 'gemini-4-hydrogen', name: 'Gemini 4 Hydrogen', levels: ['low', 'medium', 'high', 'xhigh'] },
    { id: 'gemini-4-neon', name: 'Gemini 4 Neon', levels: ['low', 'medium', 'high', 'xhigh'] },
  ],
  claude: [{ id: 'claude-opus-5-5', name: 'Claude Opus 5.5', levels: ['high'] }],
});
const names = {gpt: 'GPT', gemini: 'Gemini', claude: 'Claude'};
const levels = {low: 'Low', medium: 'Medium', high: 'High', xhigh: 'Extra (XHigh)'};

function participants(mode) {
  if (!Object.hasOwn(modePeople, mode)) throw Error('실행할 모드를 먼저 확정해 주세요.');
  return modePeople[mode];
}

function buildRequest({mode, selections, projectId, topic, goal, rounds, requestId}) {
  const families = participants(mode);
  if (!/^[a-z0-9][a-z0-9-]{1,63}$/.test(projectId)) throw Error('등록된 프로젝트 ID를 입력해 주세요.');
  if (!/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/.test(requestId)) throw Error('유효한 요청 ID가 필요해요.');
  if (!topic.trim() || topic.length > 500 || !goal.trim() || goal.length > 1200) {
    throw Error('주제 500자, 목표 1,200자 이내로 입력해 주세요.');
  }
  if (!Number.isInteger(rounds) || rounds < 1 || rounds > 2) throw Error('이 화면에서는 1~2라운드만 계획할 수 있어요.');
  if (Object.keys(selections).some(family => !families.includes(family))) throw Error('참여하지 않는 AI가 선택됐어요.');
  const normalized = {};
  for (const family of families) {
    const choice = selections[family];
    const model = catalog[family].find(item => item.id === choice?.model);
    if (!model || !model.levels.includes(choice.effort)) throw Error(names[family] + ' 모델과 추론 강도를 확인해 주세요.');
    normalized[family] = {model: model.id, effort: choice.effort};
  }
  const model_selection = {};
  for (const family of families.slice(1)) {
    model_selection[family] = normalized[family].model + '-' + normalized[family].effort;
  }
  return {
    request_id: requestId, project_id: projectId, kind: 'discussion', mode,
    style: mode === 'Red Team' ? 'Red Team' : 'Debate',
    topic: topic.trim(), goal: goal.trim(), max_rounds: mode === 'Solo' ? 1 : rounds,
    call_budget: (families.length - 1) * rounds,
    codex_selection: normalized.gpt, model_selection,
  };
}

if (typeof module !== 'undefined') module.exports = {participants, catalog, buildRequest};

if (typeof document !== 'undefined') {
  const host = document.querySelector('#step');
  const announce = document.querySelector('#status');
  const state = { mode: null, selections: {}, requestId: null };
  let pages = [{kind:'mode'}];
  let index = 0;

  function make(tag, value) {
    const el = document.createElement(tag);
    if (value !== undefined) el.textContent = value;
    return el;
  }

  function button(label, fn, active = false) {
    const el = make('button', label);
    el.type = 'button';
    if (active) el.className = 'primary';
    el.addEventListener('click', fn);
    host.append(el);
    return el;
  }

  function chooseMode(mode) {
    state.mode = mode;
    state.selections = {};
    state.requestId = null;
    pages = [{kind:'mode'}];
    participants(mode).forEach(family => {
      pages.push({kind:'model', family}, {kind:'effort', family});
    });
    pages.push({kind:'review'});
    index = 1;
    render();
  }

  function render() {
    host.replaceChildren();
    announce.textContent = '';
    const {kind, family} = pages[index];
    const title = make('h2');
    title.tabIndex = -1;
    host.append(title);
    if (kind === 'mode') {
      title.textContent = '1. 협업 모드 선택';
      for (const mode of Object.keys(modePeople)) {
        button(mode + ' · ' + modePeople[mode].map(person => names[person]).join(', '), () => chooseMode(mode));
      }
      button('Auto · 모드 고르는 도움', () => {
        announce.textContent = '간단한 판단은 Solo, 두 관점 비교는 Duo를 권장해요. 기능에 맞는 모드를 직접 확정하면 그 AI만 선택할 수 있어요.';
      });
    } else if (kind === 'model') {
      title.textContent = names[family] + ' 모델 선택';
      for (const model of catalog[family]) {
        button(model.name, () => {
          state.selections[family] = {model: model.id, effort: model.levels.length === 1 ? model.levels[0] : null};
          index += model.levels.length === 1 ? 2 : 1;
          render();
        }, state.selections[family]?.model === model.id);
      }
    } else if (kind === 'effort') {
      const model = catalog[family].find(item => item.id === state.selections[family]?.model);
      title.textContent = model.name + ' 추론 강도 선택';
      for (const level of model.levels) {
        button(levels[level], () => { state.selections[family].effort = level; index++; render(); },
          state.selections[family].effort === level);
      }
    } else {
      title.textContent = '최종 확인';
      host.append(make('p', '모드: ' + state.mode + ' · 조언만 받기 (Advisory)'));
      const summary = make('ul');
      for (const family of participants(state.mode)) {
        const {model, effort} = state.selections[family];
        summary.append(make('li', names[family] + ': ' + catalog[family].find(item => item.id === model).name +
          ' · ' + levels[effort]));
      }
      host.append(summary);
      const form = make('form');
      const entries = [
        ['projectId', '등록된 프로젝트 ID', 64],
        ['topic', '공개 가능한 가상 토론 주제', 500],
        ['goal', '토론 목표', 1200],
        ['rounds', '라운드 (1 또는 2)', null],
      ];
      for (const [key, label, max] of entries) {
        const field = make('label', label);
        const input = make('input');
        input.name = key;
        input.required = true;
        if (max) input.maxLength = max;
        if (key === 'rounds') {
          input.type = 'number'; input.min = '1'; input.max = '2'; input.value = state.mode === 'Solo' ? '1' : '2';
          input.readOnly = state.mode === 'Solo';
        }
        field.append(input);
        form.append(field);
      }
      const callEstimate = make('p');
      const roundsField = form.elements.rounds;
      const estimate = () => { callEstimate.textContent = '외부 호출 한도: ' + (participants(state.mode).length - 1) *
        Number(roundsField.value) + '회 · 재시도 없음. 유료 크레딧은 실제 실행기의 설정을 확인해야 해요.'; };
      roundsField.addEventListener('input', estimate);
      estimate();
      form.append(callEstimate);
      const build = make('button', '검토용 요청 JSON 만들기 (실행 안 함)');
      build.type = 'submit'; build.className = 'primary';
      form.append(build);
      const output = make('textarea');
      output.readOnly = true; output.rows = 12; output.hidden = true;
      output.setAttribute('aria-label', '검토용 요청 JSON');
      const copy = make('button', 'JSON 복사');
      copy.type = 'button'; copy.hidden = true;
      copy.addEventListener('click', async () => {
        try { await navigator.clipboard.writeText(output.value); announce.textContent = '복사했어요.'; }
        catch { output.focus(); output.select(); announce.textContent = '선택한 내용을 직접 복사해 주세요.'; }
      });
      form.addEventListener('input', () => { output.hidden = true; copy.hidden = true; });
      form.addEventListener('submit', event => {
        event.preventDefault();
        try {
          const values = Object.fromEntries(new FormData(form));
          output.value = JSON.stringify(buildRequest({...values, rounds:Number(values.rounds), mode:state.mode,
            selections:state.selections, requestId:crypto.randomUUID()}), null, 2);
          output.hidden = false; copy.hidden = false;
          announce.textContent = '검토용 요청만 만들었어요. 모델 호출과 실행 승인은 하지 않았어요.';
        } catch (error) { announce.textContent = error.message; }
      });
      host.append(form, output, copy);
    }
    if (index > 0) button('이전', () => {
      do { index--; } while (pages[index].kind === 'effort' &&
        catalog[pages[index].family].find(item => item.id === state.selections[pages[index].family]?.model)?.levels.length === 1);
      render();
    });
    title.focus();
  }

  render();
}

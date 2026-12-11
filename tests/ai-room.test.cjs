'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const {participants, buildRequest} = require('../ui/ai-room/room.js');
const base = {mode:'Duo', projectId:'mock-room', topic:'Pick one lunch.', goal:'Compare speed.',
  requestId:'00000000-0000-4000-8000-000000000001', rounds:2};
const gpt = {model:'gpt-6.2-sol', effort:'low'};
const gemini = {model:'gemini-4-neon', effort:'low'};
test('exact choices, two attempts, and no Claude in Duo', () => {
  const result = buildRequest({...base, selections:{gpt, gemini}});
  assert.deepEqual(participants('Duo'), ['gpt','gemini']);
  assert.deepEqual(result.codex_selection, gpt);
  assert.deepEqual(result.model_selection, {gemini:'gemini-4-neon-low'});
  assert.equal(result.call_budget, 2);
});
test('effort change stays explicit', () => {
  const result = buildRequest({...base, selections:{gpt, gemini:{...gemini, effort:'xhigh'}}});
  assert.equal(result.model_selection.gemini, 'gemini-4-neon-xhigh');
});
test('reject unselected effort, unknown model, extra AI, and unresolved Auto', () => {
  for (const value of [
    {selections:{gpt,gemini:{...gemini,effort:null}}},
    {selections:{gpt,gemini:{...gemini,model:'surprise'}}},
    {selections:{gpt,gemini,claude:{}}},
    {mode:'Auto',selections:{gpt}},
  ]) assert.throws(() => buildRequest({...base,...value}));
});
test('Solo exports zero external calls', () => {
  const result = buildRequest({...base, mode:'Solo', selections:{gpt}});
  assert.deepEqual(result.model_selection, {});
  assert.equal(result.call_budget, 0);
  assert.equal(result.max_rounds, 1);
});

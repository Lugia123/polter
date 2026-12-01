import test from 'node:test';
import assert from 'node:assert/strict';

import {
  FIXTURE_ERROR,
  MAX_TEXT_LENGTH,
  SYNTHETIC_FIXTURES,
  buildHandoffCard,
} from '../../../plugins/web-agent/chrome-extension/src/fixture.js';

const NOW = 1_700_000_000_000;

test('固定夹具都是明确标注的合成文本', () => {
  assert.ok(SYNTHETIC_FIXTURES.length >= 2);
  for (const fixture of SYNTHETIC_FIXTURES) {
    assert.equal(typeof fixture.id, 'string');
    assert.ok(fixture.label.includes('合成'));
    assert.ok(fixture.text.includes('合成'));
    assert.ok(fixture.text.length > 0);
    assert.ok(fixture.text.length <= MAX_TEXT_LENGTH);
  }
});

test('生成固定夹具交接卡：分类为 synthetic，文本原样保留', () => {
  const fixture = SYNTHETIC_FIXTURES[0];
  const result = buildHandoffCard({
    source: 'fixture',
    fixtureId: fixture.id,
    confirmed: true,
    now: NOW,
  });

  assert.equal(result.ok, true);
  assert.equal(result.card.source, 'fixture');
  assert.equal(result.card.fixtureId, fixture.id);
  assert.equal(result.card.text, fixture.text);
  assert.equal(result.card.length, fixture.text.length);
  assert.equal(result.card.classification, 'synthetic');
  assert.equal(result.card.createdAt, NOW);
  assert.deepEqual(result.card.actions, []);
});

test('手动输入的合成文本原样进入交接卡', () => {
  const text = '第一行\n第二行\t制表符与换行都保留';
  const result = buildHandoffCard({
    source: 'manual',
    text,
    confirmed: true,
    now: NOW,
  });

  assert.equal(result.ok, true);
  assert.equal(result.card.source, 'manual');
  assert.equal(result.card.fixtureId, null);
  assert.equal(result.card.text, text);
  assert.equal(result.card.length, text.length);
});

test('没有人工确认时拒绝生成交接卡', () => {
  const result = buildHandoffCard({
    source: 'fixture',
    fixtureId: SYNTHETIC_FIXTURES[0].id,
    confirmed: false,
  });
  assert.deepEqual(result, { ok: false, error: FIXTURE_ERROR.CONFIRMATION_REQUIRED });
});

test('空文本、超长文本和控制字符都被拒绝', () => {
  assert.deepEqual(
    buildHandoffCard({ source: 'manual', text: '   \n\t  ', confirmed: true }),
    { ok: false, error: FIXTURE_ERROR.EMPTY_TEXT },
  );
  assert.deepEqual(
    buildHandoffCard({
      source: 'manual',
      text: 'x'.repeat(MAX_TEXT_LENGTH + 1),
      confirmed: true,
    }),
    { ok: false, error: FIXTURE_ERROR.TEXT_TOO_LONG },
  );
  assert.deepEqual(
    buildHandoffCard({ source: 'manual', text: '合法内容\u0000隐藏', confirmed: true }),
    { ok: false, error: FIXTURE_ERROR.CONTROL_CHARACTERS },
  );
  assert.deepEqual(
    buildHandoffCard({ source: 'manual', text: null, confirmed: true }),
    { ok: false, error: FIXTURE_ERROR.EMPTY_TEXT },
  );
});

test('未知来源和未知固定夹具都被拒绝', () => {
  assert.deepEqual(
    buildHandoffCard({ source: 'clipboard', text: '合成文本', confirmed: true }),
    { ok: false, error: FIXTURE_ERROR.UNKNOWN_SOURCE },
  );
  assert.deepEqual(
    buildHandoffCard({ source: 'fixture', fixtureId: 'missing', confirmed: true }),
    { ok: false, error: FIXTURE_ERROR.UNKNOWN_FIXTURE },
  );
});

test('交接卡不携带任何可执行动作或网络入口', () => {
  const result = buildHandoffCard({
    source: 'fixture',
    fixtureId: SYNTHETIC_FIXTURES[0].id,
    confirmed: true,
    now: NOW,
  });
  assert.equal(result.ok, true);
  assert.deepEqual(result.card.actions, []);
  assert.equal(typeof result.card.send, 'undefined');
  assert.equal(typeof result.card.url, 'undefined');
});

//! 合成交接夹具（A2 UI 骨架）。
//!
//! 只接受用户手动输入/粘贴的文本，或从本文件里选取的固定合成夹具。
//! 不读取剪贴板、不读取网页、不访问账号、不联网、不发送任何内容。

export const MAX_TEXT_LENGTH = 4000;

export const FIXTURE_ERROR = Object.freeze({
  CONFIRMATION_REQUIRED: 'confirmation_required',
  UNKNOWN_SOURCE: 'unknown_source',
  UNKNOWN_FIXTURE: 'unknown_fixture',
  EMPTY_TEXT: 'empty_text',
  TEXT_TOO_LONG: 'text_too_long',
  CONTROL_CHARACTERS: 'control_characters',
});

export const FIXTURE_ERROR_LABELS = Object.freeze({
  [FIXTURE_ERROR.CONFIRMATION_REQUIRED]: '需要先确认文本是合成/非敏感内容',
  [FIXTURE_ERROR.UNKNOWN_SOURCE]: '未知的文本来源',
  [FIXTURE_ERROR.UNKNOWN_FIXTURE]: '未知的合成夹具',
  [FIXTURE_ERROR.EMPTY_TEXT]: '文本不能为空',
  [FIXTURE_ERROR.TEXT_TOO_LONG]: `文本超过 ${MAX_TEXT_LENGTH} 个字符`,
  [FIXTURE_ERROR.CONTROL_CHARACTERS]: '文本包含不允许的控制字符',
});

export const SYNTHETIC_FIXTURES = Object.freeze([
  Object.freeze({
    id: 'design-review',
    label: '合成夹具：设计摘要复核',
    text: [
      '【合成测试文本 · 不含真实源码/账号/站点数据】',
      '请复核这段本地合成摘要是否自洽：',
      '1. 扩展只展示模拟绑定与本地合成状态头；',
      '2. 不读取网页历史、网页输入或账号；',
      '3. 不自动发送、收取、轮询或访问真实站点；',
      '4. 所有状态变化都需要用户在可信扩展 UI 中主动确认。',
    ].join('\n'),
  }),
  Object.freeze({
    id: 'test-plan',
    label: '合成夹具：本地测试计划',
    text: [
      '【合成测试文本 · 不含真实源码/账号/站点数据】',
      '本地测试计划（A2 骨架）：',
      '- 正控：A/B 独立状态、人工确认后显示/移除状态头；',
      '- 负控：未确认动作被拒绝、过期/解绑/断连后不能显示状态头；',
      '- 静态审计：manifest 无永久站点权限、无内容脚本、无网络 API。',
    ].join('\n'),
  }),
]);

const CONTROL_CHARACTER_PATTERN = /[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F]/;

function findFixture(fixtureId) {
  return SYNTHETIC_FIXTURES.find((fixture) => fixture.id === fixtureId) ?? null;
}

/**
 * 生成一张只存在于当前页面内存中的交接卡。
 * source === 'fixture' 时使用固定合成夹具文本；
 * source === 'manual' 时原样保留用户手动输入的文本。
 */
export function buildHandoffCard({
  source = 'fixture',
  fixtureId = null,
  text = '',
  confirmed = false,
  now = Date.now(),
} = {}) {
  if (confirmed !== true) {
    return { ok: false, error: FIXTURE_ERROR.CONFIRMATION_REQUIRED };
  }

  let body;
  let label;
  let resolvedFixtureId = null;

  if (source === 'fixture') {
    const fixture = findFixture(fixtureId);
    if (!fixture) {
      return { ok: false, error: FIXTURE_ERROR.UNKNOWN_FIXTURE };
    }
    body = fixture.text;
    label = fixture.label;
    resolvedFixtureId = fixture.id;
  } else if (source === 'manual') {
    body = text;
    label = '手动输入的合成文本';
  } else {
    return { ok: false, error: FIXTURE_ERROR.UNKNOWN_SOURCE };
  }

  if (typeof body !== 'string' || body.trim().length === 0) {
    return { ok: false, error: FIXTURE_ERROR.EMPTY_TEXT };
  }
  if (body.length > MAX_TEXT_LENGTH) {
    return { ok: false, error: FIXTURE_ERROR.TEXT_TOO_LONG };
  }
  if (CONTROL_CHARACTER_PATTERN.test(body)) {
    return { ok: false, error: FIXTURE_ERROR.CONTROL_CHARACTERS };
  }

  return {
    ok: true,
    card: {
      source,
      fixtureId: resolvedFixtureId,
      label,
      text: body,
      length: body.length,
      classification: 'synthetic',
      createdAt: now,
      actions: [],
    },
  };
}

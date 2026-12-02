const { before, after, test } = require('node:test');
const assert = require('node:assert/strict');
const { chromium } = require('playwright');
const { renderedQueue } = require('./rendered-queue.cjs');
let browser;
before(async () => { browser = await chromium.launch({ channel: 'chromium', headless: true }); });
after(async () => { await browser.close(); });
async function fixture(ready, unacked = '0') {
  const page = await browser.newPage();
  await page.setContent(`<table><tbody><tr><td>color</td><td>Ready</td><td>${ready}</td></tr>
    <tr><td>color</td><td>Unacked</td><td>${unacked}</td></tr></tbody></table>`);
  return page;
}
test('rendered zero is accepted and recorded', async () => {
  const page = await fixture('0');
  try { assert.deepEqual(await renderedQueue(page, 0), { ready: 0, unacked: 0 }); } finally { await page.close(); }
});
test('a stale rendered 30 is rejected even when the expected instant value is zero', async () => {
  const page = await fixture('30');
  try { await assert.rejects(renderedQueue(page, 0), /queue-render/); } finally { await page.close(); }
});
test('the actual full-capacity legend is accepted', async () => {
  const page = await fixture('30');
  try { assert.deepEqual(await renderedQueue(page, 30), { ready: 30, unacked: 0 }); } finally { await page.close(); }
});
test('nonzero in-flight deliveries and nonnumeric legends cannot pass', async () => {
  for (const [ready, unacked] of [['0', '1'], ['NaN', '0']]) {
    const page = await fixture(ready, unacked);
    try { await assert.rejects(renderedQueue(page, 0), /queue-render/); } finally { await page.close(); }
  }
});

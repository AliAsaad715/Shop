// Capture the real provisioned dashboard. Credentials stay in a private input file, never in URLs or traces.
const fs = require('node:fs/promises');
const path = require('node:path');
const { chromium } = require('playwright');
const { renderedQueue } = require('./rendered-queue.cjs');

async function main() {
  const config = JSON.parse(await fs.readFile(process.argv[2], 'utf8'));
  const browser = await chromium.launch({ headless: true, channel: 'chromium' });
  try {
    const context = await browser.newContext({ viewport: { width: 1920, height: 1080 }, timezoneId: 'UTC' });
    const login = await context.request.post(`${config.url}/login`, {
      data: { user: config.user, password: config.password },
    });
    if (login.status() !== 200) throw new Error('login');
    const dashboardResponse = await context.request.get(`${config.url}/api/dashboards/uid/shop-r6-monitoring`);
    const dashboard = await dashboardResponse.json();
    const panels = dashboard.dashboard?.panels;
    if (!dashboard.meta?.provisioned || panels?.length !== 4 || dashboard.dashboard.uid !== 'shop-r6-monitoring')
      throw new Error('provisioning');
    if (panels.map(p => p.fieldConfig.defaults.unit).join(',') !== 'short,s,percent,short') throw new Error('units');
    const samples = [];
    for (const panel of panels) {
      if (panel.datasource.uid !== 'shop-prometheus') throw new Error('datasource');
      for (const target of panel.targets) {
        const query = await context.request.get(`${config.url}/api/datasources/proxy/uid/shop-prometheus/api/v1/query`, {
          params: { query: target.expr, time: String(config.to_ms / 1000) },
        });
        const data = await query.json();
        if (data.status !== 'success' || !data.data?.result?.length ||
            data.data.result.some(x => !Number.isFinite(Number(x.value?.[1])) || Number(x.value[1]) < 0))
          throw new Error('panel-data');
        if (samples.length < 2 && data.data.result.map(x => x.metric.replica).sort().join(',') !== 'api1,api2,api3')
          throw new Error('replicas');
        samples.push({ title: panel.title, expression: target.expr, response: data });
      }
    }
    const errorPercent = Number(samples[2].response.data.result[0].value[1]);
    if (config.errors_high ? errorPercent <= 5 : errorPercent !== 0) throw new Error('errors');
    if (config.queue_ready >= 0 &&
        Number(samples[3].response.data.result[0].value[1]) !== config.queue_ready) throw new Error('queue');
    const url = new URL(`${config.url}/d/shop-r6-monitoring`);
    url.searchParams.set('from', String(config.from_ms));
    url.searchParams.set('to', String(config.to_ms));
    url.searchParams.set('timezone', 'utc');
    url.searchParams.set('refresh', '');
    const page = await context.newPage();
    await page.goto(url.href, { waitUntil: 'domcontentloaded', timeout: 45000 });
    for (const panel of panels) await page.getByText(panel.title, { exact: true }).first().waitFor({ state: 'visible', timeout: 45000 });
    // Let the five real datasource queries finish and charts/font layout settle before taking the PNG.
    await page.waitForFunction(() => document.querySelectorAll('canvas').length >= 3, undefined, { timeout: 45000 });
    await page.evaluate(() => document.fonts.ready);
    await page.waitForTimeout(1500);
    const text = await page.locator('body').innerText();
    if (!['api1', 'api2', 'api3'].every(x => text.includes(x)) || /No data|Data source error|Panel plugin not found/.test(text))
      throw new Error('render');
    const rendered = await renderedQueue(page, config.queue_ready >= 0 ? config.queue_ready : undefined);
    await fs.mkdir(path.dirname(config.output), { recursive: true });
    await page.screenshot({ path: config.output, fullPage: true, animations: 'disabled' });
    await fs.writeFile(config.output.replace(/\.png$/, '.json'), JSON.stringify({
      status: 'passed', dashboard_uid: dashboard.dashboard.uid, from_ms: config.from_ms, to_ms: config.to_ms,
      captured_at: new Date().toISOString(), viewport: { width: 1920, height: 1080 },
      panel_titles: panels.map(p => p.title), units: panels.map(p => p.fieldConfig.defaults.unit),
      replica_legend: ['api1', 'api2', 'api3'], error_percent: errorPercent, samples, rendered_queue: rendered,
    }, null, 2));
    console.log('Captured and verified the four live dashboard panels.');
  } finally { await browser.close(); }
}
main().catch(error => {
  const known = ['login', 'provisioning', 'units', 'datasource', 'panel-data', 'replicas', 'errors', 'queue', 'render', 'queue-render'];
  console.error(`Grafana capture failed: ${known.includes(error.message) ? error.message : 'browser-or-render-timeout'}`);
  process.exitCode = 1;
});

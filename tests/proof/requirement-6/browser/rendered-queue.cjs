// Read the actual table legend, not an instant query that may be newer than the plotted range's last point.
async function renderedQueue(page, expectedReady) {
  try {
    const read = async label => {
      const row = page.getByText(label, { exact: true }).first().locator('xpath=ancestor::tr[1]');
      if (await row.count() !== 1) throw new Error('queue-render');
      const text = (await row.locator('td').last().innerText({ timeout: 5000 })).trim();
      if (!/^\d+(?:\.\d+)?$/.test(text)) throw new Error('queue-render');
      return Number(text);
    };
    const value = { ready: await read('Ready'), unacked: await read('Unacked') };
    if (expectedReady !== undefined && (value.ready !== expectedReady || value.unacked !== 0))
      throw new Error('queue-render');
    return value;
  } catch { throw new Error('queue-render'); }
}
module.exports = { renderedQueue };

import http from 'k6/http';
import { sleep } from 'k6';
import { Counter, Rate } from 'k6/metrics';

const mode = __ENV.MODE || 'read';
const failEvery = Number(__ENV.FAIL_EVERY || 0);
const token = open('/run/proof-token').trim();
const expected = new Rate('expected_status');
const successes = new Counter('orders_201');
const failures = new Counter('orders_503');
const byReplica = { api1: new Counter('replica_api1'), api2: new Counter('replica_api2'), api3: new Counter('replica_api3') };
const scenario = Number(__ENV.ITERATIONS || 0) > 0
  ? { executor: 'shared-iterations', vus: 1, iterations: Number(__ENV.ITERATIONS), maxDuration: '4m' }
  : { executor: 'constant-vus', vus: 1, duration: __ENV.DURATION || '3m' };
export const options = { scenarios: { signal: scenario }, thresholds: { expected_status: ['rate==1'], http_req_failed: ['rate==0'] } };
http.setResponseCallback(http.expectedStatuses(200, 201, 503));

export default function () {
  const response = mode === 'read'
    ? http.get('http://nginx/api/v1/products', { timeout: '8s' })
    : http.post('http://nginx/api/v1/orders', JSON.stringify({ lines: [{ productId: '019a2180-0000-7000-8000-000000000202', quantity: 1 }] }),
        { headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' }, timeout: '8s' });
  const wanted = mode === 'read' ? 200 : failEvery > 0 && (__ITER + 1) % failEvery === 0 ? 503 : 201;
  expected.add(response.status === wanted);
  if (response.status === 201) successes.add(1);
  if (response.status === 503) failures.add(1);
  const replica = response.headers['X-Instance'];
  if (byReplica[replica]) byReplica[replica].add(1);
  sleep(0.5);
}

export function handleSummary(data) {
  return { [`/results/k6-${__ENV.PHASE}.json`]: JSON.stringify(data, null, 2) };
}

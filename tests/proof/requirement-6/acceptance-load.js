import http from 'k6/http';
import exec from 'k6/execution';
import { sleep } from 'k6';
import { Counter, Rate } from 'k6/metrics';

const mode = __ENV.MODE;
const token = open('/run/proof-token').trim();
const expected = new Rate('expected_status');
const byInstance = new Counter('requests_by_instance');
const reads = new Counter('product_reads');
const orders = new Counter('orders_201');
const failures = new Counter('orders_503');
const scenario = mode === 'mixed'
  ? { executor: 'constant-arrival-rate', rate: 2, timeUnit: '1s', duration: '7m', preAllocatedVUs: 5, maxVUs: 10 }
  : { executor: 'constant-vus', vus: 1, duration: mode === 'fault' ? '3m' : '6m' };
export const options = {
  scenarios: { proof: scenario }, summaryTrendStats: ['avg', 'min', 'max', 'p(95)'],
  thresholds: { expected_status: ['rate==1'], http_req_failed: ['rate==0'],
    ...(mode === 'mixed' ? { dropped_iterations: ['count==0'] } : {}) },
};
http.setResponseCallback(http.expectedStatuses(200, 201, 503));

export default function () {
  const iteration = exec.scenario.iterationInTest;
  const isOrder = mode !== 'mixed' || iteration % 20 === 0;
  const response = isOrder
    ? http.post('http://nginx/api/v1/orders', JSON.stringify({ lines: [{
        productId: '019a2180-0000-7000-8000-000000000202', quantity: 1,
      }] }), { headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' }, timeout: '8s' })
    : http.get('http://nginx/api/v1/products', { timeout: '8s' });
  const wanted = !isOrder ? 200 : mode === 'fault' && (iteration + 1) % 4 === 0 ? 503 : 201;
  const instance = response.headers['X-Instance'];
  expected.add(response.status === wanted && ['api1', 'api2', 'api3'].includes(instance));
  byInstance.add(1, { replica: instance || 'missing', status: String(response.status), kind: isOrder ? 'order' : 'read' });
  if (!isOrder && response.status === 200) reads.add(1);
  if (response.status === 201) orders.add(1);
  if (response.status === 503) failures.add(1);
  if (mode !== 'mixed') sleep(0.5);
}
export function handleSummary(data) {
  return { [`/results/k6-${mode}.json`]: JSON.stringify({ ...data, mode }, null, 2) };
}

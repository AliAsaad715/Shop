"""Generate promtool inputs from independent signal scenarios and the actual dashboard expression."""
import json
import pathlib
import sys

root = pathlib.Path(__file__).resolve().parents[3]
output = pathlib.Path(sys.argv[1])
output.mkdir(parents=True, exist_ok=True)
rule_files = ["/etc/prometheus/rules/" + name for name in (
    "api-alerts.yml", "email-backlog.yml", "email-queue-full-demo.yml")]
queue = 'rabbitmq_detailed_queue_messages_ready{job="rabbitmq",instance="rabbitmq:15692",queue="email.order-confirmation",vhost="/"}'
ok = 'shop_api_requests_total{job="shop-api",replica="api1",status_class="2xx"}'
bad = 'shop_api_requests_total{job="shop-api",replica="api1",status_class="5xx"}'
client = 'shop_api_requests_total{job="shop-api",replica="api1",status_class="4xx"}'
error_annotations = dict(summary="API server failures exceed five percent",
    threshold="More than 5% 5xx and at least 100 completed requests in 5m, held for 1m",
    first_check="Check API error logs and Inventory availability; compare actual HTTP statuses through Nginx")
full_annotations = dict(summary="Email queue email.order-confirmation reached the isolated demo capacity",
    threshold="At least 30 ready messages for 1m; isolated queue capacity is 30",
    first_check="Check stopped workers and SMTP for email.order-confirmation, then resume the demo workers")
backlog_annotations = dict(summary="Email backlog is high on email.order-confirmation",
    threshold="At least 30 ready messages for 1m; operational budget 1 message/s and 30s wait",
    first_check="Check consumers and SMTP delivery for email.order-confirmation; tune against measured drain rate")
replica_annotations = dict(summary="API replica api2 is unavailable", threshold="up equals zero for 45s",
    first_check="Inspect api2 container state, logs and its private /metrics endpoint")


def signal(name, values):
    return dict(series=name, values=values)


def check(name, at, active=False):
    labels = dict(service="shop-api", severity="critical")
    annotations = error_annotations
    if name in ("EmailQueueFull", "EmailQueueBacklogHigh"):
        labels = dict(job="rabbitmq", instance="rabbitmq:15692", queue="email.order-confirmation", vhost="/", service="email", severity="warning")
        annotations = full_annotations if name == "EmailQueueFull" else backlog_annotations
    if name == "ApiReplicaDown":
        labels = dict(job="shop-api", instance="api2:8080", replica="api2", service="shop-api", severity="warning")
        annotations = replica_annotations
    return dict(alertname=name, eval_time=at,
        exp_alerts=[dict(exp_labels=labels, exp_annotations=annotations)] if active else [])


cases = [
    dict(name="zero traffic does not alert", interval="15s", input_series=[signal(ok,"0x40"), signal(bad,"0x40")],
        alert_rule_test=[check("ApiHighErrorRate","5m")]),
    dict(name="high failure fraction below minimum volume does not alert", interval="15s",
        input_series=[signal(ok,"0x40"), signal(bad,"0+1x12 12x28")],
        alert_rule_test=[check("ApiHighErrorRate","5m"),check("ApiHighErrorRate","10m")]),
    dict(name="exactly five percent does not alert", interval="15s",
        input_series=[signal(ok,"0+19x40"), signal(bad,"0+1x40")],
        alert_rule_test=[check("ApiHighErrorRate","6m")]),
    dict(name="client errors count in total traffic", interval="15s",
        input_series=[signal(ok,"0x40"), signal(client,"0+99x40"),signal(bad,"0+1x40")],
        alert_rule_test=[check("ApiHighErrorRate","6m")]),
    dict(name="99 completed requests is below the volume guard", interval="15s",
        input_series=[signal(ok,"0+4.45x40"), signal(bad,"0+0.5x40")],
        alert_rule_test=[check("ApiHighErrorRate","7m")]),
    dict(name="100 completed requests meets the volume guard", interval="15s",
        input_series=[signal(ok,"0+4.5x40"), signal(bad,"0+0.5x40")],
        alert_rule_test=[check("ApiHighErrorRate","7m",True)]),
    dict(name="sustained server errors fire and recover after healthy traffic", interval="15s",
        input_series=[signal(ok,"0+9x24 225+10x24"), signal(bad,"0+1x24 24x24")],
        alert_rule_test=[check("ApiHighErrorRate","1m"),check("ApiHighErrorRate","5m",True),check("ApiHighErrorRate","12m")]),
    dict(name="counter resets retain the error ratio", interval="15s",
        input_series=[signal(ok,"0+9x12 0+9x24"),signal(bad,"0+1x12 0+1x24")],
        alert_rule_test=[check("ApiHighErrorRate","8m",True)]),
    dict(name="below queue threshold", interval="15s",input_series=[signal(queue,"29x20")],
        alert_rule_test=[check("EmailQueueFull","2m"),check("EmailQueueBacklogHigh","2m")]),
    dict(name="brief queue burst does not fire",interval="15s",input_series=[signal(queue,"30 30 30 0 0 0 0 0")],
        alert_rule_test=[check("EmailQueueFull","1m"),check("EmailQueueBacklogHigh","1m")]),
    dict(name="exact queue capacity held for one minute fires then drains",interval="15s",
        input_series=[signal(queue,"0 0 0 30 30 30 30 30 0 0")],
        alert_rule_test=[check(name,at,active) for name in ("EmailQueueFull","EmailQueueBacklogHigh")
                         for at,active in (("1m30s",False),("1m45s",True),("2m",False))]),
    dict(name="replica identity hold and recovery",interval="15s",input_series=[
        signal('up{job="shop-api",replica="api1",instance="api1:8080"}',"1x10"),
        signal('up{job="shop-api",replica="api2",instance="api2:8080"}',"0 0 0 0 1 1 1 1"),
        signal('up{job="shop-api",replica="api3",instance="api3:8080"}',"1x10")],
        alert_rule_test=[check("ApiReplicaDown","30s"),check("ApiReplicaDown","45s",True),check("ApiReplicaDown","1m")]),
    dict(name="missing queue data is not invented as zero",interval="15s",input_series=[],
        alert_rule_test=[check("EmailQueueFull","2m"),check("EmailQueueBacklogHigh","2m")]),
]
dashboard = json.loads((root / "deploy/observability/grafana/dashboards/shop-monitoring.json").read_text())
panel = dashboard['panels'][2]
assert panel['targets'][0].get('instant') is True and panel['targets'][0].get('range') is False
assert [p['fieldConfig']['defaults']['unit'] for p in dashboard['panels']] == ['short','s','percent','short']
expr = panel['targets'][0]['expr']
for name, series, expected in (
    ('dashboard zero traffic is undefined', [signal(ok,'0x40'),signal(bad,'0x40')], []),
    ('dashboard healthy traffic is zero percent', [signal(ok,'0+10x40'),signal(bad,'0x40')], [dict(labels='{}',value=0)]),
    ('dashboard includes client errors in denominator', [signal(ok,'0+8x40'),signal(client,'0+1x40'),signal(bad,'0+1x40')], [dict(labels='{}',value=10)]),
):
    cases.append(dict(name=name,interval='15s',input_series=series,
        promql_expr_test=[dict(expr=expr,eval_time='6m',exp_samples=expected)]))
(output / 'alerts.test.json').write_text(json.dumps(dict(rule_files=rule_files,evaluation_interval='15s',fuzzy_compare=True,tests=cases),indent=2))
print(f'Generated {len(cases)} independent rule/dashboard scenarios')

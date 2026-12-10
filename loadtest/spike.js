// Spiky load for recipe-book (variant traffic_pattern = spiky).
// Run from Cloud Shell:
//   docker run --rm -i -e TARGET=https://<lb-ip> grafana/k6 run --insecure-skip-tls-verify - < loadtest/spike.js
// Watch scale-out in another tab:
//   watch -n5 "gcloud compute ssh <server> --tunnel-through-iap --command 'sudo k3s kubectl -n recipe get hpa,pods'"
import http from "k6/http";
import { check, sleep } from "k6";

const TARGET = __ENV.TARGET;

export const options = {
  insecureSkipTLSVerify: true,
  stages: [
    { duration: "1m", target: 5 },    // quiet
    { duration: "30s", target: 120 }, // spike 1
    { duration: "4m", target: 120 },  // hold: HPA adds pods, MIG adds a node
    { duration: "30s", target: 5 },   // drop
    { duration: "3m", target: 5 },    // quiet: watch scale-in
    { duration: "30s", target: 150 }, // spike 2
    { duration: "2m", target: 150 },
    { duration: "1m", target: 0 },
  ],
  thresholds: {
    http_req_failed: ["rate<0.01"],
    http_req_duration: ["p(95)<1000"],
  },
};

export default function () {
  const r = Math.random();
  let res;
  if (r < 0.6) {
    res = http.get(`${TARGET}/api/items?limit=20`);
  } else if (r < 0.8) {
    res = http.post(`${TARGET}/api/items`, JSON.stringify({ title: `Recipe ${__VU}-${__ITER}`, description: "flour, water, salt" }), {
      headers: { "content-type": "application/json" },
    });
  } else {
    // CPU-heavier path (password policy check)
    res = http.post(`${TARGET}/api/admin/check-password`, JSON.stringify({ password: `RecipeBook${__ITER}Password` }), {
      headers: { "content-type": "application/json" },
    });
  }
  check(res, { "status < 500": (x) => x.status < 500 });
  sleep(0.2);
}

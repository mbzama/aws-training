'use strict';

/**
 * Express API terminating TLS itself on port 8860.
 *
 * Request flow this app is built to demonstrate:
 *
 *   client --HTTPS:443--> ALB (ACM cert) --HTTPS:8860--> this process (self-signed cert)
 *
 * The ALB re-encrypts the second hop. It does NOT validate the target's
 * certificate, which is why a self-signed cert on the instance is fine.
 */

const fs = require('node:fs');
const https = require('node:https');
const os = require('node:os');
const express = require('express');

const PORT = Number.parseInt(process.env.PORT ?? '8860', 10);
const HOST = process.env.HOST ?? '0.0.0.0';
const TLS_KEY_PATH = process.env.TLS_KEY_PATH ?? './certs/server.key';
const TLS_CERT_PATH = process.env.TLS_CERT_PATH ?? './certs/server.crt';

const STARTED_AT = new Date();

// ---------------------------------------------------------------------------
// EC2 instance metadata (IMDSv2). Resolved once at startup; absent locally.
// ---------------------------------------------------------------------------

const IMDS_BASE = 'http://169.254.169.254/latest';
const IMDS_TIMEOUT_MS = 1000;

let instance = { onEc2: false, reason: 'IMDS lookup still in progress' };

async function imds(path, options = {}) {
  const res = await fetch(`${IMDS_BASE}${path}`, {
    ...options,
    signal: AbortSignal.timeout(IMDS_TIMEOUT_MS),
  });
  if (!res.ok) throw new Error(`IMDS ${path} responded ${res.status}`);
  return res.text();
}

async function loadInstanceMetadata() {
  try {
    const token = await imds('/api/token', {
      method: 'PUT',
      headers: { 'X-aws-ec2-metadata-token-ttl-seconds': '21600' },
    });
    const headers = { 'X-aws-ec2-metadata-token': token };

    const [instanceId, availabilityZone, instanceType, privateIp] = await Promise.all([
      imds('/meta-data/instance-id', { headers }),
      imds('/meta-data/placement/availability-zone', { headers }),
      imds('/meta-data/instance-type', { headers }),
      imds('/meta-data/local-ipv4', { headers }),
    ]);

    instance = { onEc2: true, instanceId, availabilityZone, instanceType, privateIp };
  } catch (err) {
    instance = { onEc2: false, reason: `IMDS unreachable: ${err.message}` };
  }
}

// ---------------------------------------------------------------------------
// App
// ---------------------------------------------------------------------------

const app = express();

// The ALB is the only thing that talks to us, so X-Forwarded-* can be trusted.
// This makes req.ip the real client IP and req.protocol the client-side scheme.
app.set('trust proxy', true);
app.disable('x-powered-by');
app.use(express.json({ limit: '100kb' }));

app.use((req, res, next) => {
  const startedAt = process.hrtime.bigint();
  res.on('finish', () => {
    const ms = Number(process.hrtime.bigint() - startedAt) / 1e6;
    console.log(
      JSON.stringify({
        ts: new Date().toISOString(),
        method: req.method,
        path: req.originalUrl,
        status: res.statusCode,
        durationMs: Number(ms.toFixed(2)),
        clientIp: req.ip,
      })
    );
  });
  next();
});

/**
 * ALB target group health check hits this. Keep it cheap and dependency-free:
 * anything that can fail here takes the instance out of service.
 */
app.get('/health', (_req, res) => {
  res.json({
    status: 'ok',
    uptimeSeconds: Math.round(process.uptime()),
    startedAt: STARTED_AT.toISOString(),
  });
});

/**
 * The interesting one: shows what survived each hop of the flow.
 * X-Forwarded-Proto is "https" (client -> ALB) while req.socket.encrypted
 * proves the ALB -> EC2 hop was also TLS.
 */
app.get('/api/info', (req, res) => {
  res.json({
    message: 'Served by Express over HTTPS, behind an Application Load Balancer',
    server: {
      hostname: os.hostname(),
      listeningPort: PORT,
      tlsOnThisHop: Boolean(req.socket.encrypted),
      nodeVersion: process.version,
    },
    instance,
    request: {
      clientIp: req.ip,
      clientProtocol: req.protocol,
      forwardedFor: req.get('x-forwarded-for') ?? null,
      forwardedProto: req.get('x-forwarded-proto') ?? null,
      forwardedPort: req.get('x-forwarded-port') ?? null,
      albTraceId: req.get('x-amzn-trace-id') ?? null,
      host: req.get('host') ?? null,
    },
  });
});

// Small in-memory collection so there is something to exercise beyond GETs.
// Per-instance and lost on restart, by design.
const items = [{ id: 1, name: 'first item', createdAt: STARTED_AT.toISOString() }];
let nextItemId = 2;

app.get('/api/items', (_req, res) => {
  res.json({ count: items.length, items });
});

app.post('/api/items', (req, res) => {
  const name = typeof req.body?.name === 'string' ? req.body.name.trim() : '';
  if (!name) {
    return res.status(400).json({ error: 'Body must be JSON with a non-empty "name" string' });
  }

  const item = { id: nextItemId++, name, createdAt: new Date().toISOString() };
  items.push(item);
  res.status(201).json(item);
});

app.use((req, res) => {
  res.status(404).json({ error: 'Not found', path: req.originalUrl });
});

app.use((err, _req, res, _next) => {
  console.error('Unhandled error:', err);
  res.status(500).json({ error: 'Internal server error' });
});

// ---------------------------------------------------------------------------
// Boot
// ---------------------------------------------------------------------------

function readTlsMaterial() {
  try {
    return {
      key: fs.readFileSync(TLS_KEY_PATH),
      cert: fs.readFileSync(TLS_CERT_PATH),
    };
  } catch (err) {
    console.error(
      `Cannot read TLS material (key=${TLS_KEY_PATH} cert=${TLS_CERT_PATH}): ${err.message}\n` +
        'Locally, generate a dev pair with: npm run certs'
    );
    process.exit(1);
  }
}

const server = https.createServer(readTlsMaterial(), app);

server.listen(PORT, HOST, () => {
  console.log(`Express HTTPS API listening on https://${HOST}:${PORT}`);
  loadInstanceMetadata().then(() => {
    console.log(
      instance.onEc2
        ? `Running on EC2 ${instance.instanceId} (${instance.availabilityZone})`
        : `Not running on EC2 (${instance.reason})`
    );
  });
});

for (const signal of ['SIGTERM', 'SIGINT']) {
  process.on(signal, () => {
    console.log(`${signal} received, shutting down`);
    server.close(() => process.exit(0));
  });
}

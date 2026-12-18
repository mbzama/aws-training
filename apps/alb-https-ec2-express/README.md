# alb-https-ec2-express

Minimal Express API that terminates TLS itself on port **8860**. It is the workload for the [`alb-https-ec2-express`](../../iac/terraform-templates/alb-https-ec2-express) Terraform module, which demonstrates this flow:

```
client ──HTTPS:443──▶ ALB ──HTTPS:8860──▶ EC2 (this app)
         ACM cert              self-signed cert
```

Both hops are encrypted. The ALB terminates the client's TLS session and opens a **new** TLS session to the instance; it does not validate the target's certificate, which is why a self-signed cert on the instance is enough.

## Endpoints

| Method | Path | Purpose |
|--------|------|---------|
| `GET` | `/health` | ALB target group health check. Cheap and dependency-free. |
| `GET` | `/api/info` | The interesting one — instance identity plus the `X-Forwarded-*` headers the ALB added. |
| `GET` | `/api/items` | List the in-memory demo collection. |
| `POST` | `/api/items` | Add an item. Body: `{"name": "..."}`. |

`/api/info` is what makes the flow visible:

```jsonc
{
  "server": {
    "tlsOnThisHop": true,        // the ALB -> EC2 hop was itself TLS
    "listeningPort": 8860
  },
  "instance": {
    "onEc2": true,
    "instanceId": "i-0abc...",   // which instance served you
    "availabilityZone": "us-east-1a"
  },
  "request": {
    "clientIp": "203.0.113.10",  // real client, recovered from X-Forwarded-For
    "forwardedProto": "https",   // client -> ALB scheme
    "forwardedPort": "443",
    "albTraceId": "Root=1-..."   // correlate with ALB access logs
  }
}
```

`clientIp` and `clientProtocol` are accurate because the app sets `trust proxy` — the ALB is the only thing allowed to reach port 8860, so its `X-Forwarded-*` headers can be believed.

## Configuration

All optional; the defaults match what Terraform sets on the instance.

| Variable | Default | Meaning |
|----------|---------|---------|
| `PORT` | `8860` | HTTPS listen port |
| `HOST` | `0.0.0.0` | Bind address |
| `TLS_KEY_PATH` | `./certs/server.key` | Private key |
| `TLS_CERT_PATH` | `./certs/server.crt` | Certificate |

## Run locally

```bash
npm install
npm run certs      # self-signed pair into ./certs (gitignored)
npm start
```

Then, with `-k` because the cert is self-signed:

```bash
curl -k https://localhost:8860/health
curl -k https://localhost:8860/api/info
curl -k -X POST https://localhost:8860/api/items \
  -H 'Content-Type: application/json' \
  -d '{"name":"widget"}'
```

Locally, `/api/info` reports `instance.onEc2: false` — IMDS is only reachable from an EC2 instance.

## How it reaches EC2

**First boot.** The Terraform module reads `server.js` and `package.json` from this directory and bakes them into the instance's `user_data`, which installs Node, generates the instance's TLS pair with `openssl`, and runs the app under a systemd unit (`express-api`) as an unprivileged user.

**After that.** Edit the source here and run the deploy script, which pushes it to the running instance over SSM and restarts the service in about 15 seconds:

```bash
cd ../../iac/terraform-templates/alb-https-ec2-express
./deploy-app.sh
```

It syntax-checks the code locally and again on the instance before restarting, and rolls back to the previous version if the app fails to serve afterwards.

Note that `terraform apply` **does not** redeploy app changes to a running instance — the module sets `ignore_changes = [user_data]` so app edits don't show up as pending instance replacements. `deploy-app.sh` is the path for app changes; Terraform's copy only matters when a new instance is created.

To watch it on the instance:

```bash
aws ssm start-session --target <instance-id>
sudo journalctl -u express-api -f
```

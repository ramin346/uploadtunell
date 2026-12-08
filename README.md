# Uploadtunell — independent XHTTP split-upload transport

**Experimental clean-room Go implementation.** Original code, no copied CP-Tunnel sources, no publisher binaries, no licensing/telemetry server, no runtime remote-management component. Standard-library only.

> ⚠️ TEST BUILD, not yet validated end-to-end with a real Xray/VLESS XHTTP client and two VPS. Do not deploy to production before compatibility, load and security testing. The synthetic proxy tests are not proof of correct XHTTP behavior for all clients.

## Architecture

```text
XHTTP client --- POST TLS ---> Iran/upload :443 --- POST mTLS ---> exit :9443 --+
                                                                            |
XHTTP client <--- GET TLS ---- exit public :443 ------------------------------+--> Xray VLESS/XHTTP
                                                                                  127.0.0.1:19101
```

The upload node only accepts HTTP POST requests for explicitly configured XHTTP paths. It relays them to the exit node's backhaul over mutually authenticated TLS. The exit node's public endpoint only accepts GET for these paths; the exit node's private mTLS listener only accepts POST. Both terminate at a local Xray HTTP/XHTTP inbound. This is **not** a generic TCP port forwarder or an implementation of the XHTTP client protocol itself. The Xray core handles VLESS/UUIDs. The client must support separate XHTTP upload and download addresses, often called `downloadSettings`.

**Required network condition:** The client needs working network access to BOTH public addresses. If the exit public IP is blocked by the user's network, the split download path can still fail.

## Build and test

Requires Go 1.23 or newer on the build machine, Ubuntu Linux + systemd on servers.

```bash
git clone https://github.com/ramin346/uploadtunell.git
cd uploadtunell
go test ./...
go vet ./...
go build -o uploadtunell ./cmd/uploadtunell
```

No external Go packages are downloaded. Build the appropriate Linux architecture; an AMD64 target can be cross-compiled with `GOOS=linux GOARCH=amd64 go build -o uploadtunell ./cmd/uploadtunell`.

## Certificates

On your trusted computer, create a **private** certificate authority and separate node identities:

```bash
bash scripts-generate-certs.sh ./private-pair
```

Never commit `private-pair` or any private keys. Copy to **exit**: `ca.pem`, `backhaul.pem`, `backhaul.key`. Copy to **upload**: `ca.pem`, `upload-client.pem`, `upload-client.key`. Never transfer `ca.key` to either VPS. Each certificate has a 180-day validity; CA expires after one year. Generate a unique CA for each server pair, rotate before expiry.

Each public listener ALSO needs its own normal public-trust TLS certificate (e.g. Let's Encrypt): `up.example.org` in Iran and `down.example.org` on exit. The internal mTLS certificates are not replacements for the public certificates.

## Exit node (outside Iran)

1. Provide an Xray inbound for VLESS over XHTTP on `127.0.0.1:19101` (local TLS off), with `/connect/shop` path and mode `auto`. Actual support depends on installed Xray version.
2. Copy `examples/exit.json` to `/etc/uploadtunell/config.json`; set real public certificate paths and local Xray address.
3. Put private certificates in `/etc/uploadtunell/` (directory 0700, private keys 0600).
4. Permit port 9443 TCP **only from Iran/upload server IP** (also restrict IPv6 if applicable). Permit public 443 TCP to intended clients. Do not expose port 19101 on the internet.

## Upload node (Iran)

1. Copy `examples/upload.json` to `/etc/uploadtunell/config.json` and replace the example backhaul IP (`203.0.113.20` is documentation-only).
2. Put ONLY upload node's own private cert/key and `ca.pem` in `/etc/uploadtunell/`.
3. Provide a public-trust TLS certificate for the Iran upload DNS name.
4. Permit public 443 TCP and outbound TCP to exit:9443. No Xray is required on Iran.

## Install on each node

Transfer the binary and the templates manually with SCP/SFTP. This project will not run untrusted `curl | bash` installers.

```bash
sudo install -m 0755 uploadtunell /usr/local/bin/uploadtunell
sudo install -d -m 0700 /etc/uploadtunell
# Place config.json and the correct certificates/keys in that directory.
sudo chmod 0600 /etc/uploadtunell/config.json /etc/uploadtunell/*.key
sudo uploadtunell -config /etc/uploadtunell/config.json -check
sudo cp examples/uploadtunell.service /etc/systemd/system/uploadtunell.service
sudo systemctl daemon-reload
sudo systemctl enable --now uploadtunell
sudo systemctl status uploadtunell
sudo journalctl -u uploadtunell -n 50 --no-pager
```

Use a dedicated test VPS pair. **Port 443 must be free on both systems**; do not overwrite existing PasarGuard/REALITY listeners. The example systemd service runs as root to bind port 443; further hardening via dedicated unprivileged user/capabilities is recommended for production.

For Xray's client config, use the same path on both endpoints and configure separate XHTTP upload/download TLS hostnames. The exact JSON syntax depends on the client/Xray version. We deliberately avoid outputting an untested VLESS URI.

## Security / limitations

- No remote administration server, callbacks to external vendors, account activation, auto-update service or remote script execution.
- Exit backhaul uses mutual TLS, with a private CA; upload pins TLS hostname and CA. Public endpoints use normal TLS certificates.
- HTTP methods and paths are restricted; not an unrestricted open proxy. Xray handles user credentials.
- No built-in per-IP rate limits, bandwidth quotas, active stream caps, unattended certificate renewal or authenticated admin dashboard yet.
- Not yet verified under long-lived request-body streaming, HTTP/2 backpressure, many-user load, disconnects, or Xray-specific XHTTP multiplexing.
- The package does not promise to evade operator-level IP blocks or prevent traffic leaks. Validate your own environment.

## Tests needed before production

Run the unit tests, then real-world Xray/VLESS split-XHTTP GET+POST integration with a supported client. Test mTLS invalid certificates, path/method denies, multiple active streams, sustained downloads/uploads, interruptions, certificate rotation, resource usage and failure recovery. This repository's passing unit tests **do not** constitute a full security audit.

## Removal

```bash
sudo systemctl disable --now uploadtunell
sudo rm -f /etc/systemd/system/uploadtunell.service /usr/local/bin/uploadtunell
sudo systemctl daemon-reload
```

Securely delete or archive role-specific private keys by your own retention policy.

License: MIT.

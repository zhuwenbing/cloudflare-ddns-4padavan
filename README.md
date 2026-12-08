# Cloudflare DDNS for Padavan

`cloudflare_ddns.sh` is a small DDNS client for Cloudflare, written for POSIX `/bin/sh` and BusyBox ash. It uses the Cloudflare API v4, looks up records by name/type, and only updates records when the public IP changes.

## Requirements

- `/bin/sh` compatible shell
- `curl` with HTTPS support
- `awk`, `sed`, `tr`, `dirname`
- A Cloudflare API Token with `Zone.DNS:Edit` permission

## Cloudflare setup

1. Go to **My Profile → API Tokens → Create Token**.
2. Use the **Edit zone DNS** template, or create a custom token with:
   - `Zone.DNS:Edit`
   - Zone Resources limited to the domain you need.
3. Copy the token. It is shown only once.
4. Find the Zone ID on the domain overview page.

Do not use a Global API Key unless you have a specific reason; it has access to the whole account.

## Install

```bash
install -m 755 cloudflare_ddns.sh /usr/bin/cloudflare_ddns.sh
cp cloudflare_ddns.conf.example /etc/storage/cloudflare_ddns.conf
chmod 600 /etc/storage/cloudflare_ddns.conf
```

Edit the config:

```ini
api_token=YOUR_API_TOKEN
zone_id=YOUR_ZONE_ID
domain=example.com

# host:type:proxied:ttl
records=home:A:false:1,@:AAAA:false:1

# Optional; this is the default:
# state_file=/etc/storage/cloudflare-ddns/lastIPs
```

`records` supports multiple entries separated by commas:

- `home` → `home.example.com`
- `@` → `example.com`
- full hostname → used as-is
- `A` / `AAAA`
- `proxied` → `true` for the orange cloud, `false` for DNS-only
- `ttl` → `1` for Auto, or `60`–`86400`

The script queries the record ID by name and type, so you do not need to hardcode record IDs. The record must already exist.

## Usage

```bash
cloudflare_ddns.sh -c /etc/storage/cloudflare_ddns.conf
```

Options:

```text
-c, --config-file <file>  Config file, default /etc/storage/cloudflare_ddns.conf
-f, --force               Update even when the cached IP is unchanged
-q, --quiet               Suppress success output
-h, --help                Show help
-V, --version             Show version
```

Exit codes:

- `0`: all configured records are up to date
- `1`: at least one lookup/update failed
- `9`: arguments or configuration error

## Scheduling

Cron:

```cron
*/5 * * * * /usr/bin/cloudflare_ddns.sh -c /etc/storage/cloudflare_ddns.conf -q
```

The script uses a lock directory under the state directory to avoid overlapping cron runs.

## Authentication

Recommended:

```ini
api_token=YOUR_API_TOKEN
```

Legacy Global API Key (not recommended):

```ini
auth_email=you@example.com
auth_key=YOUR_GLOBAL_API_KEY
```

If `api_token` is set, it takes precedence.

## Public IP detection

- IPv4: `https://ipv4.icanhazip.com`, fallback `https://api.ipify.org`
- IPv6: `https://ipv6.icanhazip.com`, fallback `https://api64.ipify.org`
- IPs are validated before being sent to Cloudflare.
- If one address family is unavailable, only that record fails; other records continue.

## Notes

- The state file only stores record keys and public IPs.
- State is updated only after a successful API update.
- Failed records are removed from state so the next run retries.
- The API endpoint is still the Cloudflare v4 DNS records API; authentication via API Token is the current recommended method.
- Keep the config file mode `600`; it contains the API token.
- For HTTPS to work on Padavan, the firmware must have a usable CA bundle.

## Changelog

- 2026/12/8: v2.0.0
  - POSIX `/bin/sh` / BusyBox ash compatible.
  - API Token authentication, with legacy Global API Key fallback.
  - Config file; no hardcoded zone ID, record ID, email, or key.
  - Record lookup by name and type.
  - A/AAAA, per-record `proxied` and TTL.
  - IP validation, HTTPS, timeouts, failure propagation.
  - Atomic state updates and lock directory.
  - `--force`, `--quiet`.
- 2021/12/2: Optimize API result detection.

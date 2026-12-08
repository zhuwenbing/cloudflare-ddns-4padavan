#!/bin/sh
#
# Cloudflare DDNS for Padavan
# POSIX / BusyBox ash compatible.
#
# API: https://developers.cloudflare.com/api/
#
set -u

BASE_URL="https://api.cloudflare.com/client/v4"
VERSION="Cloudflare DDNS v2.0.0 (2026.12.8)"

CONFIG_FILE="/etc/storage/cloudflare_ddns.conf"
API_TOKEN=""
AUTH_EMAIL=""
AUTH_KEY=""
ZONE_ID=""
DOMAIN=""
RECORDS=""
STATE_FILE=""
FORCE=0
QUIET=0
FAILED=0
IP4=""
IP6=""
LOCK_DIR=""

log() {
    [ "$QUIET" = 1 ] && return 0
    printf '%s %s\n' "$(date '+%F %T')" "$*"
}

err() {
    printf '%s ERROR: %s\n' "$(date '+%F %T')" "$*" >&2
}

trim() {
    printf '%s' "$1" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

show_help() {
    cat <<EOF
$VERSION

Usage: cloudflare_ddns.sh [options]

Options:
  -c, --config-file <file>  Config file (default: $CONFIG_FILE)
  -f, --force               Update even if the cached IP is unchanged
  -q, --quiet               Suppress success output
  -h, --help                Show this help
  -V, --version             Show version

Config:
  api_token=...             API Token with Zone.DNS Edit permission
  zone_id=...               Cloudflare Zone ID
  domain=example.com        Root domain
  records=home:A:false:1,@:AAAA:false:1
  state_file=/etc/storage/cloudflare-ddns/lastIPs

Legacy auth (not recommended):
  auth_email=...
  auth_key=...

EOF
    exit 0
}

show_version() {
    echo "$VERSION"
    exit 0
}

read_config() {
    [ -f "$CONFIG_FILE" ] || {
        err "Config file not found: $CONFIG_FILE"
        exit 9
    }

    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%%#*}"
        line="$(trim "$line")"
        [ -z "$line" ] && continue
        case "$line" in
            *=*) ;;
            *) continue ;;
        esac

        key="$(trim "${line%%=*}")"
        value="$(trim "${line#*=}")"

        case "$key" in
            api_token) API_TOKEN="$value" ;;
            auth_email) AUTH_EMAIL="$value" ;;
            auth_key) AUTH_KEY="$value" ;;
            zone_id) ZONE_ID="$value" ;;
            domain) DOMAIN="$value" ;;
            records) RECORDS="$RECORDS,$value" ;;
            state_file) STATE_FILE="$value" ;;
        esac
    done < "$CONFIG_FILE"
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -c|--config-file)
                [ "$#" -ge 2 ] || { err "Missing value for $1"; exit 9; }
                CONFIG_FILE="$2"
                shift 2
                ;;
            -f|--force)
                FORCE=1
                shift
                ;;
            -q|--quiet)
                QUIET=1
                shift
                ;;
            -h|--help)
                show_help
                ;;
            -V|--version)
                show_version
                ;;
            *)
                err "Unknown option: $1"
                exit 9
                ;;
        esac
    done
}

validate_config() {
    if [ -z "$ZONE_ID" ]; then
        err "zone_id is missing"
        exit 9
    fi
    case "$ZONE_ID" in
        *[!0-9a-fA-F]*|"")
            err "Invalid zone_id"
            exit 9
            ;;
    esac
    [ "${#ZONE_ID}" -eq 32 ] || {
        err "Invalid zone_id length"
        exit 9
    }

    if [ -z "$API_TOKEN" ]; then
        if [ -z "$AUTH_EMAIL" ] || [ -z "$AUTH_KEY" ]; then
            err "Set api_token, or legacy auth_email and auth_key"
            exit 9
        fi
    fi

    if [ -z "$RECORDS" ]; then
        err "No records configured"
        exit 9
    fi

    [ -n "$DOMAIN" ] || log "Warning: domain is empty; records must be full names"

    STATE_FILE="${STATE_FILE:-/etc/storage/cloudflare-ddns/lastIPs}"
    lock_parent="$(dirname "$STATE_FILE")"
    if ! mkdir -p "$lock_parent"; then
        err "Cannot create state directory: $lock_parent"
        exit 1
    fi
}

acquire_lock() {
    LOCK_DIR="$(dirname "$STATE_FILE")/lock.d"

    if mkdir "$LOCK_DIR" 2>/dev/null; then
        echo $$ > "$LOCK_DIR/pid"
        trap 'rm -rf "$LOCK_DIR"' EXIT INT TERM
        return 0
    fi

    old_pid="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
    if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
        err "Another instance is already running"
        exit 0
    fi

    rm -rf "$LOCK_DIR"
    if ! mkdir "$LOCK_DIR" 2>/dev/null; then
        err "Cannot acquire lock"
        exit 1
    fi
    echo $$ > "$LOCK_DIR/pid"
    trap 'rm -rf "$LOCK_DIR"' EXIT INT TERM
}

api_curl() {
    if [ -n "$API_TOKEN" ]; then
        curl --silent --show-error --fail \
            --connect-timeout 10 --max-time 30 \
            --retry 2 --retry-delay 2 --retry-connrefused \
            -H "Authorization: Bearer $API_TOKEN" \
            -H "Content-Type: application/json" \
            "$@"
    else
        curl --silent --show-error --fail \
            --connect-timeout 10 --max-time 30 \
            --retry 2 --retry-delay 2 --retry-connrefused \
            -H "X-Auth-Email: $AUTH_EMAIL" \
            -H "X-Auth-Key: $AUTH_KEY" \
            -H "Content-Type: application/json" \
            "$@"
    fi
}

json_success() {
    printf '%s' "$1" | sed -n \
        -e 's/.*"success"[[:space:]]*:[[:space:]]*true.*/true/p' \
        -e 's/.*"success"[[:space:]]*:[[:space:]]*false.*/false/p' |
        head -n 1
}

json_record_id() {
    printf '%s' "$1" | sed -n \
        's/.*"id"[[:space:]]*:[[:space:]]*"\([a-fA-F0-9]\{32\}\)".*/\1/p' |
        head -n 1
}

ipv4_valid() {
    case "$1" in
        ""|*[!0-9.]*) return 1 ;;
    esac

    old_ifs="$IFS"
    IFS=.
    set -- $1
    IFS="$old_ifs"

    [ "$#" -eq 4 ] || return 1
    for octet in "$@"; do
        case "$octet" in
            ""|*[!0-9]*) return 1 ;;
        esac
        [ "$octet" -le 255 ] || return 1
    done
    return 0
}

ipv6_valid() {
    case "$1" in
        ""|*[!0-9a-fA-F:]*) return 1 ;;
    esac
    case "$1" in
        *:*:*) return 0 ;;
    esac
    return 1
}

get_public_ip() {
    type="$1"

    if [ "$type" = "A" ]; then
        [ -n "$IP4" ] && {
            printf '%s' "$IP4"
            return 0
        }
        for url in "https://ipv4.icanhazip.com" "https://api.ipify.org"; do
            ip="$(curl --silent --show-error --fail \
                --connect-timeout 10 --max-time 20 "$url" 2>/dev/null)" || continue
            ip="$(printf '%s' "$ip" | tr -d '\r\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
            if ipv4_valid "$ip"; then
                IP4="$ip"
                printf '%s' "$IP4"
                return 0
            fi
        done
        return 1
    fi

    [ -n "$IP6" ] && {
        printf '%s' "$IP6"
        return 0
    }
    for url in "https://ipv6.icanhazip.com" "https://api64.ipify.org"; do
        ip="$(curl --silent --show-error --fail \
            --connect-timeout 10 --max-time 20 "$url" 2>/dev/null)" || continue
        ip="$(printf '%s' "$ip" | tr -d '\r\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
        if ipv6_valid "$ip"; then
            IP6="$ip"
            printf '%s' "$IP6"
            return 0
        fi
    done
    return 1
}

state_get() {
    [ -f "$STATE_FILE" ] || return 0
    awk -v k="$1" '$1 == k { print $2; exit }' "$STATE_FILE"
}

state_set() {
    key="$1"
    ip="$2"
    tmp="${STATE_FILE}.tmp.$$"
    if [ -f "$STATE_FILE" ]; then
        awk -v k="$key" -v ip="$ip" \
            '$1 != k { print } END { print k, ip }' "$STATE_FILE" > "$tmp" || return 1
    else
        printf '%s %s\n' "$key" "$ip" > "$tmp" || return 1
    fi
    mv -f "$tmp" "$STATE_FILE"
}

state_del() {
    key="$1"
    [ -f "$STATE_FILE" ] || return 0
    tmp="${STATE_FILE}.tmp.$$"
    awk -v k="$key" '$1 != k { print }' "$STATE_FILE" > "$tmp" && mv -f "$tmp" "$STATE_FILE"
}

get_record_id() {
    fqdn="$1"
    type="$2"

    response="$(api_curl \
        "$BASE_URL/zones/$ZONE_ID/dns_records?type=$type&name=$fqdn&per_page=1")" || {
        err "Failed to query record: $fqdn $type"
        return 1
    }

    success="$(json_success "$response")"
    [ "$success" = "true" ] || {
        err "Cloudflare query rejected: $fqdn $type"
        return 1
    }

    id="$(json_record_id "$response")"
    [ -n "$id" ] || {
        err "Record not found: $fqdn $type"
        return 1
    }
    printf '%s' "$id"
}

update_record() {
    fqdn="$1"
    type="$2"
    ip="$3"
    record_id="$4"
    proxied="$5"
    ttl="$6"

    body="$(printf '{"type":"%s","name":"%s","content":"%s","ttl":%s,"proxied":%s}' \
        "$type" "$fqdn" "$ip" "$ttl" "$proxied")"

    response="$(api_curl -X PUT \
        -H "Content-Type: application/json" \
        --data-binary "$body" \
        "$BASE_URL/zones/$ZONE_ID/dns_records/$record_id")" || {
        err "Failed to update record: $fqdn $type"
        return 1
    }

    success="$(json_success "$response")"
    [ "$success" = "true" ] || {
        err "Cloudflare update rejected: $fqdn $type"
        return 1
    }
    return 0
}

resolve_fqdn() {
    host="$1"
    case "$host" in
        "@")
            [ -n "$DOMAIN" ] || {
                err "@ requires domain in config"
                return 1
            }
            printf '%s' "$DOMAIN"
            ;;
        *.*)
            printf '%s' "$host"
            ;;
        *)
            [ -n "$DOMAIN" ] || {
                err "Short host '$host' requires domain in config"
                return 1
            }
            printf '%s.%s' "$host" "$DOMAIN"
            ;;
    esac
}

process_records() {
    old_ifs="$IFS"
    IFS=','
    set -- $RECORDS
    IFS="$old_ifs"

    for entry in "$@"; do
        entry="$(trim "$entry")"
        [ -z "$entry" ] && continue

        old_ifs="$IFS"
        IFS=':'
        set -- $entry
        IFS="$old_ifs"

        host="$1"
        type="$2"
        proxied="${3:-false}"
        ttl="${4:-1}"

        case "$type" in
            A|AAAA) ;;
            *)
                err "Invalid record type '$type' in '$entry'"
                FAILED=1
                continue
                ;;
        esac

        case "$proxied" in
            true|false) ;;
            *)
                err "Invalid proxied value '$proxied' in '$entry'"
                FAILED=1
                continue
                ;;
        esac

        case "$ttl" in
            ""|*[!0-9]*)
                err "Invalid TTL '$ttl' in '$entry'"
                FAILED=1
                continue
                ;;
        esac

        fqdn="$(resolve_fqdn "$host")" || {
            FAILED=1
            continue
        }

        ip="$(get_public_ip "$type")" || {
            err "Cannot determine public $type address"
            FAILED=1
            continue
        }

        key="$fqdn|$type"
        known_ip="$(state_get "$key")"

        if [ "$FORCE" -eq 0 ] && [ -n "$known_ip" ] && [ "$known_ip" = "$ip" ]; then
            log "$fqdn $type unchanged ($ip)"
            continue
        fi

        record_id="$(get_record_id "$fqdn" "$type")" || {
            FAILED=1
            continue
        }

        if update_record "$fqdn" "$type" "$ip" "$record_id" "$proxied" "$ttl"; then
            if state_set "$key" "$ip"; then
                log "$fqdn $type updated to $ip"
            else
                err "Updated $fqdn $type but failed to save state"
                FAILED=1
            fi
        else
            state_del "$key"
            FAILED=1
        fi
    done
}

parse_args "$@"
read_config
validate_config
acquire_lock
process_records
exit "$FAILED"

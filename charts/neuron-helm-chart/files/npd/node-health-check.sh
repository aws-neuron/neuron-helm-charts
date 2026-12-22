#!/bin/bash
# NPD custom plugin: reports Neuron uncorrectable errors from the node health API.
# The first line of stdout becomes the NodeCondition message.
# Only bash and awk are used: the upstream NPD image has no HTTP client or JSON parser.
#
# A device has a UE when its health lists the component (`hbm` or `sram`) and the
# component's uncorrected ECC counter is above 0. Observer also lists the component when the
# counter is unreadable, and lists `hbm` for repairable HBM errors, so the counter decides.
#
# Parsing of the response:
#   1. GET /api/v1/devices over HTTP/1.0 and split the response into status line and body.
#   2. Split the body on "device_id": each piece after the first is one device, starting
#      with its ID. This relies on the fixed devices JSON layout for Train 14.
#   3. In each device's "health" object, collect the IDs with "sram" or "hbm" in
#      unhealthy_components, and the IDs whose health is missing or has state "unknown".
#   4. POST /api/v1/query once with the counter of every listed device and component, and
#      keep each device whose value is above 0. Observer answers in request order.
#   5. Exit 1 if any device has a UE, 2 if a device's health or counter is unknown,
#      otherwise 0.

set -u

HOST="${OBSERVER_HOST:-${HOST_IP:-127.0.0.1}}"
PORT="${OBSERVER_PORT:-7001}"
REQUEST_TIMEOUT_SECS="${OBSERVER_REQUEST_TIMEOUT_SECS:-4}"

# NPD custom plugin exit codes.
NPD_OK=0
NPD_PROBLEM=1
NPD_UNKNOWN=2

# Observer component names, the counter that confirms each as a UE, and the message label.
HBM_COMPONENT="hbm"
HBM_UE_METRIC="mem_ecc_unrepairable_uncorrected"
HBM_UE_LABEL="HBM_UNCORRECTABLE_ERROR"
SRAM_COMPONENT="sram"
SRAM_UE_METRIC="sram_ecc_uncorrected"
SRAM_UE_LABEL="SRAM_UNCORRECTABLE_ERROR"
# Suggested action for any uncorrectable error.
UE_ACTION="DoNotUse"

# Exit code of `timeout` when it stops the command (GNU coreutils).
TIMEOUT_EXPIRED=124

RESPONSE=""
BODY=""
ERROR=""

# http_request METHOD PATH [BODY]: sends the request over HTTP/1.0, so the server closes
# the connection after the response, and stores the raw response in RESPONSE. All requests
# share REQUEST_TIMEOUT_SECS so the plugin stays within NPD's rule timeout. Sets ERROR on
# failure.
http_request() {
  local rc remaining=$((REQUEST_TIMEOUT_SECS - SECONDS))
  ERROR=""
  if [ "$remaining" -lt 1 ]; then
    ERROR="timeout"
    return 1
  fi
  RESPONSE=$(timeout "$remaining" bash -c '
    exec 3<>"/dev/tcp/$0/$1" || exit 1
    if [ -n "$4" ]; then
      printf "%s %s HTTP/1.0\r\nHost: %s\r\nContent-Type: application/json\r\nContent-Length: %s\r\n\r\n%s" \
        "$2" "$3" "$0" "${#4}" "$4" >&3
    else
      printf "%s %s HTTP/1.0\r\nHost: %s\r\n\r\n" "$2" "$3" "$0" >&3
    fi
    cat <&3' "$HOST" "$PORT" "$1" "$2" "${3:-}" 2>/dev/null)
  rc=$?
  if [ "$rc" -eq "$TIMEOUT_EXPIRED" ]; then
    ERROR="timeout"
  elif [ "$rc" -ne 0 ]; then
    ERROR="connection error"
  fi
  [ -z "$ERROR" ]
}

# parse_http_response: splits RESPONSE into the status code and BODY. Sets ERROR unless the
# status is 200 and the body is not empty.
parse_http_response() {
  local status_line code
  BODY=""
  status_line=${RESPONSE%%$'\n'*}
  status_line=${status_line%$'\r'}
  code=${status_line#* }
  code=${code%% *}
  case $RESPONSE in
    *$'\r\n\r\n'*) BODY=${RESPONSE#*$'\r\n\r\n'} ;;
  esac
  if [ -z "$status_line" ]; then
    ERROR="empty response"
  elif [ "$code" = "503" ]; then
    ERROR="not ready (HTTP 503)"
  elif [ "$code" != "200" ]; then
    ERROR="HTTP ${code:-invalid status line}"
  elif [ -z "$BODY" ]; then
    ERROR="empty body"
  fi
  [ -z "$ERROR" ]
}

# read_devices: reads the devices JSON on stdin and prints one line:
#   "DEVICES <sram ids>|<hbm ids>|<unknown ids>"   comma-separated device IDs
#   "UNKNOWN <reason>"                              the body is not a device list
# The devices API returns a JSON array with one object per device, each starting with
# "device_id", so splitting the body on "device_id" gives one record per device.
# Components and state are read only from the record's flat "health" object, so the same
# strings elsewhere in the device do not count.
read_devices() {
  awk -v hbm_c="\"$HBM_COMPONENT\"" -v sram_c="\"$SRAM_COMPONENT\"" '
    BEGIN { RS = "\"device_id\"[ \t\r\n]*:" }
    NR == 1 { if ($0 !~ /^[ \t\r\n]*\[/) bad = 1; next }
    {
      devices++
      id = $0 + 0
      health = ""
      if (match($0, /"health"[ \t\r\n]*:[ \t\r\n]*\{[^}]*\}/)) health = substr($0, RSTART, RLENGTH)
      uc = ""
      if (match(health, /"unhealthy_components"[ \t\r\n]*:[ \t\r\n]*\[[^]]*\]/)) uc = substr(health, RSTART, RLENGTH)
      if (index(uc, sram_c)) sram = sram (sram == "" ? "" : ",") id
      if (index(uc, hbm_c)) hbm = hbm (hbm == "" ? "" : ",") id
      if (health == "" || health ~ /"state"[ \t\r\n]*:[ \t\r\n]*"unknown"/)
        unknown = unknown (unknown == "" ? "" : ",") id
      last = $0
    }
    END {
      if (bad || (devices > 0 && last !~ /\][ \t\r\n]*$/)) print "UNKNOWN parse failure"
      else if (devices == 0) print "UNKNOWN no devices reported"
      else print "DEVICES " sram "|" hbm "|" unknown
    }'
}

# read_counters N: reads a /api/v1/query response on stdin and prints one word per result:
# U (value above 0), Z (value 0) or N (null or no value), or BAD when the body is not one
# complete JSON object or its results array does not hold exactly N entries. Completeness is
# checked over the whole body, so a response cut anywhere, including after the results
# array, is rejected.
read_counters() {
  awk -v n="$1" '
    BEGIN { RS = "\001" }
    {
      # Walk the body: it must be a single object whose braces and brackets balance at the end.
      depth = 0; in_str = 0; esc = 0; closed = 0; len = length($0)
      for (i = 1; i <= len; i++) {
        c = substr($0, i, 1)
        if (closed && c !~ /[ \t\r\n]/) { print "BAD"; exit }
        if (in_str) {
          if (esc) esc = 0
          else if (c == "\\") esc = 1
          else if (c == "\"") in_str = 0
        } else if (c == "\"") in_str = 1
        else if (c == "{" || c == "[") { if (depth == 0 && c != "{") { print "BAD"; exit }; depth++ }
        else if (c == "}" || c == "]") { depth--; if (depth == 0) closed = 1; if (depth < 0) { print "BAD"; exit } }
      }
      if (!closed || in_str) { print "BAD"; exit }

      if (!match($0, /"results"[ \t\r\n]*:[ \t\r\n]*\[/)) { print "BAD"; exit }
      rest = substr($0, RSTART + RLENGTH)
      out = ""
      count = 0
      while (1) {
        if (match(rest, /^[ \t\r\n]*null[ \t\r\n]*/)) {
          word = "N"
        } else if (match(rest, /^[ \t\r\n]*\{[^{}]*\}[ \t\r\n]*/)) {
          item = substr(rest, RSTART, RLENGTH)
          len = RLENGTH
          word = "N"
          if (match(item, /"value"[ \t\r\n]*:[ \t\r\n]*[0-9]+/)) {
            value = substr(item, RSTART, RLENGTH)
            sub(/^"value"[ \t\r\n]*:[ \t\r\n]*/, "", value)
            word = (value ~ /^0+$/) ? "Z" : "U"
          }
          RLENGTH = len
        } else if (count == 0 && match(rest, /^[ \t\r\n]*\]/)) {
          break
        } else {
          print "BAD"; exit
        }
        rest = substr(rest, RLENGTH + 1)
        out = out word " "
        count++
        if (rest ~ /^,/) { rest = substr(rest, 2); continue }
        if (rest ~ /^\]/) break
        print "BAD"; exit
      }
      print (count == n ? out : "BAD")
    }'
}

# counter_ues HBM_IDS SRAM_IDS: queries the UE counter of each listed device in one request.
# Sets HBM_UE and SRAM_UE to the IDs above 0 and MISSING to the IDs with no value.
# Returns 1 and sets ERROR if the query fails or the response is incomplete.
HBM_UE=""
SRAM_UE=""
MISSING=""
counter_ues() {
  local id key i=0 query="" keys="" parsed
  local -a results
  for id in ${1//,/ }; do
    query="$query${query:+,}{\"target\":{\"device\":$id},\"metric\":\"$HBM_UE_METRIC\",\"strategy\":\"sum\"}"
    keys="$keys hbm:$id"
  done
  for id in ${2//,/ }; do
    query="$query${query:+,}{\"target\":{\"device\":$id},\"metric\":\"$SRAM_UE_METRIC\",\"strategy\":\"sum\"}"
    keys="$keys sram:$id"
  done
  http_request POST /api/v1/query "[$query]" && parse_http_response || return 1
  set -- $keys
  parsed=$(printf '%s' "$BODY" | read_counters $#)
  if [ "$parsed" = BAD ]; then
    ERROR="incomplete response"
    return 1
  fi
  read -r -a results <<< "$parsed"
  for key in "$@"; do
    id=${key#*:}
    case ${results[i]}:${key%%:*} in
      U:hbm) add_ids HBM_UE "$id" ;;
      U:sram) add_ids SRAM_UE "$id" ;;
      N:*) add_ids MISSING "$id" ;;
    esac
    i=$((i + 1))
  done
}

# add_ids VAR IDS: appends each comma-separated ID in IDS to VAR, skipping IDs already in it.
add_ids() {
  local id
  for id in ${2//,/ }; do
    case ",${!1}," in
      *",$id,"*) ;;
      *) printf -v "$1" '%s' "${!1}${!1:+,}$id" ;;
    esac
  done
}

# list IDS: "3,7" -> "3, 7" for the condition message.
list() { printf '%s' "${1//,/, }"; }

unavailable() {
  echo "node health unavailable: $1"
  exit "$NPD_UNKNOWN"
}

main() {
  local devices sram hbm unknown failed="" categories="" message=""
  http_request GET /api/v1/devices && parse_http_response || unavailable "$ERROR"

  devices=$(printf '%s' "$BODY" | read_devices)
  case $devices in
    DEVICES\ *) ;;
    *) unavailable "${devices#UNKNOWN }" ;;
  esac
  IFS='|' read -r sram hbm unknown <<< "${devices#DEVICES }"

  # A failed counter query gives Unknown; a device with no counter value counts as unknown.
  if [ -n "$hbm$sram" ]; then
    if counter_ues "$hbm" "$sram"; then
      add_ids unknown "$MISSING"
    else
      failed="ECC counter: $ERROR"
    fi
  fi

  if [ -n "$HBM_UE" ]; then
    categories="$HBM_UE_LABEL"
    message="$HBM_UE_LABEL: device $(list "$HBM_UE")"
  fi
  if [ -n "$SRAM_UE" ]; then
    categories="$categories${categories:+, }$SRAM_UE_LABEL"
    message="$message${message:+; }$SRAM_UE_LABEL: device $(list "$SRAM_UE")"
  fi

  if [ -n "$message" ]; then
    echo "[$categories] $message. Suggested action: $UE_ACTION"
    exit "$NPD_PROBLEM"
  elif [ -n "$failed" ]; then
    unavailable "$failed"
  elif [ -n "$unknown" ]; then
    unavailable "health unknown for device $(list "$unknown")"
  fi

  echo "Neuron has no uncorrectable error"
  exit "$NPD_OK"
}

# Run only when executed, so tests can source the functions.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main
fi

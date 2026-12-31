#!/bin/bash
# ==============================================================================
# Nanit RTMP Stream Health Check
#
# Reads real video packets from every camera listed in session.json. If a camera
# delivers nothing for MAX_FAILURES consecutive checks, restarts the nanit
# container.
#
# A restart briefly interrupts every camera, so restarts are rate limited:
#   - no camera working:         at most every COOLDOWN_ALL_DOWN seconds
#   - another camera is working: at most every COOLDOWN_SOME_UP seconds
#
# Deploy to /opt/nanit/ on the PRIMARY container only.
# Run via systemd timer (nanit-healthcheck.timer) every 3 minutes.
# ==============================================================================

SESSION_FILE="${SESSION_FILE:-/opt/nanit/data/session.json}"
STATE_DIR="${STATE_DIR:-/run/nanit-healthcheck}"
LOG_FILE="${LOG_FILE:-/var/log/nanit-healthcheck.log}"
RTMP_BASE="${RTMP_BASE:-rtmp://127.0.0.1:1935/local}"
RESTART_CMD="${RESTART_CMD:-docker restart nanit}"
MAX_FAILURES="${MAX_FAILURES:-2}"
COOLDOWN_ALL_DOWN="${COOLDOWN_ALL_DOWN:-1800}"
COOLDOWN_SOME_UP="${COOLDOWN_SOME_UP:-21600}"

mkdir -p "${STATE_DIR}" || exit 1

log() {
    echo "$(date "+%Y-%m-%d %H:%M:%S") $1" >> "${LOG_FILE}"
}

# Succeeds only if the camera delivers video packets
probe() {
    docker exec go2rtc timeout 20 ffprobe -v error -rw_timeout 10000000 \
        -select_streams v:0 -show_entries packet=size -read_intervals '%+#5' \
        -of csv=p=0 "${RTMP_BASE}/$1" 2>/dev/null | grep -q '^[0-9]'
}

# The probe runs inside go2rtc's container; without it nothing can be judged
if ! docker exec go2rtc true 2>/dev/null; then
    log "WARNING: go2rtc container not available, skipping check"
    exit 0
fi

mapfile -t CAMERAS < <(jq -r '.babies[]? | "\(.uid)\t\(.name)"' "${SESSION_FILE}" 2>/dev/null)
if [[ "${#CAMERAS[@]}" -eq 0 ]]; then
    log "WARNING: No cameras found in ${SESSION_FILE}, skipping check"
    exit 0
fi

# Probe all cameras at once so a dead one does not delay the rest
PIDS=()
for cam in "${CAMERAS[@]}"; do
    probe "${cam%%$'\t'*}" &
    PIDS+=("$!")
done

HEALTHY=0
DOWN=()
for i in "${!CAMERAS[@]}"; do
    uid="${CAMERAS[$i]%%$'\t'*}"
    name="${CAMERAS[$i]#*$'\t'}"
    file="${STATE_DIR}/${uid}.failures"

    if wait "${PIDS[$i]}"; then
        HEALTHY=$((HEALTHY + 1))
        if [[ -f "${file}" ]]; then
            rm -f "${file}"
            log "OK: ${name} is streaming again"
        fi
        continue
    fi

    failures=$(( $(cat "${file}" 2>/dev/null || echo 0) + 1 ))
    echo "${failures}" > "${file}"
    if [[ "${failures}" -le "${MAX_FAILURES}" ]]; then
        log "WARNING: No video from ${name} (failure ${failures}/${MAX_FAILURES})"
    fi
    if [[ "${failures}" -ge "${MAX_FAILURES}" ]]; then
        DOWN+=("${name}")
    fi
done

[[ "${#DOWN[@]}" -eq 0 ]] && exit 0

COOLDOWN="${COOLDOWN_ALL_DOWN}"
[[ "${HEALTHY}" -gt 0 ]] && COOLDOWN="${COOLDOWN_SOME_UP}"
NOW=$(date +%s)
LAST=$(cat "${STATE_DIR}/last-restart" 2>/dev/null || echo 0)
[[ $((NOW - LAST)) -lt "${COOLDOWN}" ]] && exit 0

log "RESTARTING: nanit container, no video from: ${DOWN[*]}"
echo "${NOW}" > "${STATE_DIR}/last-restart"
if ! ${RESTART_CMD} >> "${LOG_FILE}" 2>&1; then
    log "ERROR: restart failed"
    exit 1
fi

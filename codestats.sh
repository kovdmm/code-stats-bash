# shellcheck shell=bash disable=SC2317,SC2329
# Refer https://gitlab.com/code-stats/code-stats-bash

# Stopped earlier because of errors: stay silent, even if sourced again.
[[ -n ${_codestats_stopped-} ]] && return 0

_codestats_version="0.0.1"

# Sourcing the script again must neither reset the counters nor hook twice.
declare -g -i _codestats_xp=${_codestats_xp:-0}
declare -g -i _codestats_pulse_time=${_codestats_pulse_time:-${EPOCHSECONDS}}

# Each `curl` call is forked into a background subshell to keep the
# interactive shell responsive, so it cannot change variables of this shell.
# It talks to us through files in this temp directory instead:
#   errors   one line per consecutive error
#   back.*   XP of a send that certainly did not arrive (to be sent again)
#   stop     the server told us to stop (contains the reason)
_codestats_dir=${_codestats_dir-}
_codestats_pid=${_codestats_pid-}

# Logging: write to file if CODESTATS_LOG_FILE is set and exists
_codestats_log()
{
    if [[ -w ${CODESTATS_LOG_FILE} ]]; then
        echo "$(\date +%FT%T%:z) ($$) $*" >> "${CODESTATS_LOG_FILE}"
    fi
}

# Pulse sending function
_codestats_send_pulse()
{
    # A background request asked us to stop (e.g. redirect)
    if [[ -e ${_codestats_dir}/stop ]]; then
        local reason
        read -r reason < "${_codestats_dir}/stop"
        _codestats_stop "${reason}"
        return
    fi

    # Check that error count hasn't been exceeded
    local -a errors=()
    if [[ -r ${_codestats_dir}/errors ]]; then
        mapfile -t errors < "${_codestats_dir}/errors"
    fi
    local -i error_count=${#errors[@]}
    if ((error_count > 4)); then
        _codestats_log "Received too many consecutive errors! Stopping..."
        _codestats_stop "Received ${error_count} consecutive errors when trying to save XP."
        return
    fi

    # Take back the XP of sends that failed; it goes out with this pulse
    local file n
    for file in "${_codestats_dir}"/back.*; do
        [[ -f ${file} ]] || continue
        read -r n < "${file}"
        [[ ${n} =~ ^[0-9]+$ ]] && _codestats_xp+=${n}
        rm -f "${file}"
    done

    # If there's accumulated XP, send it
    if ((_codestats_xp > 0)); then
        local url="${CODESTATS_API_URL:-https://codestats.net}/api/my/pulses"

        _codestats_log "Sending pulse (${_codestats_xp} xp) to ${url}"

        local payload
        payload=$(_codestats_payload "${_codestats_xp}")

        # sub shell to disable job finish message
        # [1]+  Done                    \curl XXX
        # Ignore SIGHUP, so that closing the terminal does not kill the request.
        (
            trap '' HUP
            _codestats_request "${url}" "${payload}" "${_codestats_xp}" &> /dev/null &
        )

        _codestats_xp=0
    fi
}

# Send one request and handle the answer. Runs in the background.
# The API key is read from stdin (`--header @-`), so that it does not show up
# in the process list.
_codestats_request()
{
    local _status
    _status=$(
        \curl \
            --max-time 5 \
            --header "Content-Type: application/json" \
            --header @- \
            --user-agent "code-stats-bash/${_codestats_version}" \
            --data "$2" \
            --request POST \
            --silent \
            --output /dev/null \
            --write-out "%{http_code}" \
            "$1" \
            <<< "X-API-Token: ${CODESTATS_API_KEY}"
    )
    _codestats_handle_response_status "${_status}" $? "$3"
}

# XP of a send that did not arrive: the shell takes it back on the next pulse
_codestats_give_back()
{
    # write under a name the shell does not look at, then rename atomically
    local file="${_codestats_dir}/tmp.${BASHPID}"
    echo "$1" > "${file}" && mv "${file}" "${_codestats_dir}/back.${BASHPID}"
}

# Error handling based on HTTP status ($1), curl exit code ($2) and XP ($3)
_codestats_handle_response_status()
{
    local _status=$1
    case ${_status} in
    000)
        _codestats_log "Network error (curl exit code $2)!"
        # don't stop; maybe the network will start working eventually.
        # Send the XP again only if it certainly did not arrive (could not
        # resolve or connect); after a timeout the server may have got it,
        # and losing a little is better than counting twice.
        case $2 in
        6 | 7) _codestats_give_back "$3" ;;
        esac
        ;;
    200 | 201)
        _codestats_log "Success (${_status})!"
        # clear error count
        : > "${_codestats_dir}/errors"
        ;;
    3*)
        _codestats_log "Unexpected redirect ${_status}!"
        # this problem will probably not go away. stop immediately.
        echo "Server responded with a redirect. Perhaps code-stats-bash is out of date?" > "${_codestats_dir}/stop"
        ;;
    4* | 5*)
        _codestats_log "Server responded with error ${_status}!"
        # some of 4xx and 5xx statuses may indicate a temporary problem
        echo "${_status}" >> "${_codestats_dir}/errors"
        _codestats_give_back "$3"
        ;;
    *)
        _codestats_log "Unexpected response status ${_status}!"
        # whatever happened, stop if it persists
        echo "${_status}" >> "${_codestats_dir}/errors"
        ;;
    esac
}

# Create API payload
_codestats_payload()
{
    cat << EOF
{
    "coded_at": "$(\date +%FT%T%:z)",
    "xps": [{"language": "Terminal (Bash)", "xp": ${1}}]
}
EOF
}

# Check time since last pulse; maybe send pulse
_codestats_poll()
{
    _codestats_xp+=1
    if ((EPOCHSECONDS - _codestats_pulse_time > 10)); then
        _codestats_send_pulse
        _codestats_pulse_time=${EPOCHSECONDS}
    fi
}

_codestats_exit()
{
    _codestats_log "Shell is exiting. Calling _codestats_send_pulse one last time."
    _codestats_send_pulse

    # remove temp directory
    [[ -d ${_codestats_dir} ]] && rm -rf -- "${_codestats_dir}"
}

# EXIT trap: send the last XP, then run the trap that was set before us.
# Subshells and `bash -c` do not inherit it, but check anyway.
_codestats_exit_trap()
{
    local -i status=$?
    if [[ ${BASHPID} == "${_codestats_pid}" ]]; then
        _codestats_exit
    fi
    if [[ -n ${_codestats_old_exit_trap-} ]]; then
        (exit "${status}") # the old trap sees the original $?
        eval "${_codestats_old_exit_trap}"
    fi
}

_codestats_init()
{
    _codestats_log "Initializing code-stats-bash@${_codestats_version}..."

    if [[ ! -d ${_codestats_dir} ]]; then
        _codestats_dir=$(mktemp -d) || return
        _codestats_pid=${BASHPID}
    fi

    # Keep an EXIT trap set before us: `trap -p` prints it quoted for reuse
    local old
    old=$(trap -p EXIT)
    if [[ ${old} != *_codestats_exit_trap* ]]; then
        if [[ -n ${old} ]]; then
            local -a words
            eval "words=(${old})" # trap -- 'command' EXIT
            _codestats_old_exit_trap=${words[2]}
        fi
        trap _codestats_exit_trap EXIT
    fi

    if [[ ${PROMPT_COMMAND-} != *_codestats_poll* ]]; then
        PROMPT_COMMAND="_codestats_poll; $PROMPT_COMMAND"
    fi

    _codestats_log "Initialization complete."
}

# Stop because there was an error. Overwrite handler functions.
_codestats_stop()
{
    _codestats_log "Stopping bash-code-stats. Overwriting hook functions with no-ops."
    echo >&2 "code-stats-bash: $* Stopping."
    _codestats_stopped=1
    _codestats_poll()
    {
        true
    }
    _codestats_exit()
    {
        true
    }

    # remove temp directory
    [[ -d ${_codestats_dir} ]] && rm -rf -- "${_codestats_dir}"
}

if [[ -n ${CODESTATS_API_KEY} ]]; then
    _codestats_init
else
    echo "code-stats-bash requires CODESTATS_API_KEY to be set!"
    false
fi

if [[ -n ${CODESTATS_LOG_FILE} && ! -w ${CODESTATS_LOG_FILE} ]]; then
    echo "Warning: CODESTATS_LOG_FILE needs to exist and be writable!"
fi

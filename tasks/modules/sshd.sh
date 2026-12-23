#!/bin/bash

#########################################
## DO NOT EXECUTE THIS SCRIPT DIRECTLY ##
#########################################

# Hardens the SSH daemon configuration: enforces PermitRootLogin no,
# PasswordAuthentication no, and an AllowUsers list in which every user is locked
# to specific IP addresses or CIDR ranges (user@address). Existing unrestricted
# users are picked up and must be restricted or removed. Accounts that need to be
# reachable from anywhere (e.g. GitLab's git user) can be approved as user@*,
# which is remembered on later runs. Also patches the cloud-init SSH drop-in if
# present.
#
# Nothing is written until all questions are answered. The files are backed up,
# checked with `sshd -t`, and restored unless the operator confirms that a new
# login works.
#
# Usage: sshd_configure <return_var> <username> [allow_skip] [setup_authorized_keys]
#   return_var              Name of the caller's variable to set to "true" or "false"
#   username                Service user — always included in AllowUsers
#   allow_skip              Optional: "true" to offer a skip option (default: "false")
#   setup_authorized_keys   Optional: "true" to prompt adding a public key before
#                           restarting SSH — use during initial server setup (default: "false")

_SSHD_CONFIG="/etc/ssh/sshd_config"
_SSHD_DROPIN_DIR="/etc/ssh/sshd_config.d"
_SSHD_CONFIRM_TIMEOUT=300

# Prints the IP address of the operator's SSH connection, or nothing if unknown.
_sshd_client_ip() {
    local _conn="${SSH_CONNECTION:-}"
    local _tmux_conn

    # Inside tmux the shell variable can be left over from an earlier connection
    if [ -n "${TMUX:-}" ]; then
        _tmux_conn=$(tmux show-environment SSH_CONNECTION 2>/dev/null)
        case $_tmux_conn in
        SSH_CONNECTION=*) _conn="${_tmux_conn#SSH_CONNECTION=}" ;;
        esac
    fi

    local _ip="${_conn%% *}"
    _ip="${_ip%%\%*}"          # drop IPv6 zone id
    printf '%s' "${_ip#::ffff:}" # unwrap IPv4-mapped addresses
}

# Validates one IP address or CIDR range and prints it in canonical form.
# sshd refuses ranges with host bits set (e.g. 10.0.1.5/24), so those are
# rejected here. Errors are printed to stderr.
_sshd_normalise_source() {
    python3 -I - "$1" <<'PY'
import ipaddress
import sys

raw = sys.argv[1]
try:
    if "%" in raw:
        raise ValueError("zone ids are not supported")
    net = ipaddress.ip_network(raw, strict=False)
    if net.prefixlen == 0:
        raise ValueError("this would allow every address")
    if "/" in raw and ipaddress.ip_address(raw.split("/")[0]) != net.network_address:
        raise ValueError(f"host bits are set, did you mean {net}?")
except ValueError as error:
    sys.exit(f"  Rejected '{raw}': {error}")

print(net.network_address if net.prefixlen == net.max_prefixlen else net)
PY
}

# Succeeds if the IP address is covered by at least one of the sources.
# Usage: _sshd_ip_covered <ip> <source>...
_sshd_ip_covered() {
    [ -n "$1" ] || return 1
    python3 -I - "$@" <<'PY'
import fnmatch
import ipaddress
import sys

ip = ipaddress.ip_address(sys.argv[1])
for source in sys.argv[2:]:
    try:
        if ip in ipaddress.ip_network(source, strict=False):
            sys.exit(0)
    except ValueError:  # hostname or wildcard pattern
        if fnmatch.fnmatch(str(ip), source):
            sys.exit(0)
sys.exit(1)
PY
}

# Prints the config files that may hold global directives.
_sshd_config_files() {
    printf '%s\n' "$_SSHD_CONFIG"
    local _f
    for _f in "$_SSHD_DROPIN_DIR"/*.conf; do
        [ -f "$_f" ] && printf '%s\n' "$_f"
    done
}

# Prints every AllowUsers entry outside Match blocks, one per line.
_sshd_current_allow_users() {
    local _f _files
    mapfile -t _files < <(_sshd_config_files)
    for _f in "${_files[@]}"; do
        sudo cat "$_f" | awk '
            tolower($1) == "match" { in_match = 1 }
            !in_match && tolower($1) == "allowusers" {
                for (i = 2; i <= NF; i++) { if ($i ~ /^#/) break; print $i }
            }'
    done
}

# Sets a global directive: the first occurrence is replaced and any others are
# removed. Match blocks are left untouched.
# Usage: _sshd_set_directive <file> <name> <value> <add_if_missing>
#   An empty value removes the directive.
_sshd_set_directive() {
    local _file="$1" _tmp
    _tmp=$(mktemp) || return 1

    sudo cat "$_file" | awk -v name="$2" -v value="$3" -v add="$4" '
        function emit() { if (!done && value != "") print name " " value; done = 1 }
        tolower($1) == "match" { if (add == "true") emit(); in_match = 1 }
        !in_match && tolower($1) == tolower(name) { emit(); next }
        { print }
        END { if (add == "true") emit() }
    ' >"$_tmp" || { rm -f "$_tmp"; return 1; }

    sudo tee "$_file" <"$_tmp" >/dev/null
    local _status=$?
    rm -f "$_tmp"
    return $_status
}

# Asks for IPs/CIDR ranges until the resulting list is valid and not empty.
# Adds to the array named by $1, which may already hold sources to keep.
# Usage: _sshd_ask_sources <array_name> <client_ip>
_sshd_ask_sources() {
    local -n _sources="${1}"
    local _ip="${2}"
    local _answer _line _item _clean _valid

    while true; do
        local _new=()
        _valid="true"

        if [ -n "$_ip" ] && ! _sshd_ip_covered "$_ip" "${_sources[@]}"; then
            read -r -p "  Allow your current IP ${_ip}? [Y/n]: " _answer
            [[ "${_answer,,}" == n* ]] || _new+=("$_ip")
        fi

        read -r -p "  Extra IPs or CIDR ranges (space/comma separated, Enter for none): " _line
        for _item in ${_line//,/ }; do
            if _clean=$(_sshd_normalise_source "$_item"); then
                _new+=("$_clean")
            else
                _valid="false"
            fi
        done

        [ "$_valid" = "true" ] || continue

        if [ $((${#_sources[@]} + ${#_new[@]})) -eq 0 ]; then
            printf "  At least one address is required.\n"
            continue
        fi

        _sources+=("${_new[@]}")
        return
    done
}

# Interactive: walks through every user and builds the new AllowUsers value.
# Usage: _sshd_build_allow_users <return_var> <username> <client_ip>
_sshd_build_allow_users() {
    local -n _value_out="${1}"
    local _username="${2}"
    local _ip="${3}"

    local -A _hosts=() _open=() _any=()
    local _users=() _entry _user _host

    while read -r _entry; do
        [ -n "$_entry" ] || continue
        if [[ "$_entry" == *@* ]]; then
            _user="${_entry%@*}"
            _host="${_entry##*@}"
        else
            _user="$_entry"
            _host=""
        fi

        [ -n "${_hosts[$_user]+set}" ] || { _users+=("$_user"); _hosts[$_user]=""; }

        case $_host in
        "*") _any[$_user]="true" ;; # approved on an earlier run
        "" | "0.0.0.0/0" | "::/0") _open[$_user]="true" ;;
        *) _hosts[$_user]+="${_host} " ;;
        esac
    done < <(_sshd_current_allow_users)

    [ -n "${_hosts[$_username]+set}" ] || { _users+=("$_username"); _hosts[$_username]=""; }

    local _result_entries=()
    local _current _choice _default _new_user _i=0

    set -f # entries may contain * or ?, which must not expand to file names
    while true; do
        # After the listed users, offer to add ones that are missing
        if [ "$_i" -ge "${#_users[@]}" ]; then
            printf "\nAdd any other user who needs SSH access (e.g. git). Anyone not listed is blocked.\n"
            read -r -p "Username (Enter to finish): " _new_user
            [ -n "$_new_user" ] || break

            if [[ ! "$_new_user" =~ ^[A-Za-z_][A-Za-z0-9_.-]*\$?$ ]] || ! id "$_new_user" &>/dev/null; then
                printf "  No such user on this server.\n"
            elif [ -n "${_hosts[$_new_user]+set}" ]; then
                printf "  Already covered above.\n"
            else
                _users+=("$_new_user")
                _hosts[$_new_user]=""
            fi
            continue
        fi

        _user="${_users[$_i]}"
        ((_i += 1))
        read -ra _current <<<"${_hosts[$_user]}"

        # The operator's own account is never left open to every address
        if [ -n "${_any[$_user]:-}" ] && [ "$_user" = "$_username" ]; then
            _open[$_user]="true"
            unset "_any[$_user]"
        fi

        printf "\nUser: \e[1m%s\e[0m" "$_user"
        [ "$_user" = "$_username" ] && printf " \e[2m(you)\e[0m"
        printf "\n"

        if [ -n "${_any[$_user]:-}" ]; then
            printf "  Currently allowed from: any address (approved earlier)\n"
            _current=()
            _default=1
        elif [ -n "${_open[$_user]:-}" ]; then
            printf "  Currently allowed from: \e[1mANY ADDRESS\e[0m"
            [ ${#_current[@]} -gt 0 ] && printf " (also listed: %s)" "${_current[*]}"
            printf "\n"
            _default=3
        elif [ ${#_current[@]} -gt 0 ]; then
            printf "  Currently allowed from: %s\n" "${_current[*]}"
            _default=1
        else
            printf "  Not in AllowUsers yet.\n"
            _default=3
        fi

        while true; do
            if [ -n "${_any[$_user]:-}" ]; then
                printf "  1) keep   3) restrict to addresses"
            elif [ "$_default" = "1" ]; then
                printf "  1) keep   2) add addresses   3) replace addresses"
            elif [ ${#_current[@]} -gt 0 ]; then
                printf "  2) keep listed and add more   3) replace addresses"
            else
                printf "  3) set addresses"
            fi
            if [ "$_user" != "$_username" ]; then
                printf "   4) remove user"
                [ -z "${_any[$_user]:-}" ] && printf "   5) allow any address"
            fi
            printf "\n"

            read -r -p "  Choice [${_default}]: " _choice
            _choice="${_choice:-$_default}"

            case $_choice in
            1)
                [ -n "${_any[$_user]:-}" ] && { _current=("*"); break; }
                [ "$_default" = "1" ] && break
                ;;
            2) [ ${#_current[@]} -gt 0 ] && { _sshd_ask_sources _current "$_ip"; break; } ;;
            3) _current=(); _sshd_ask_sources _current "$_ip"; break ;;
            4) [ "$_user" != "$_username" ] && { _current=(); break; } ;;
            5) [ "$_user" != "$_username" ] && { _current=("*"); break; } ;;
            esac
            printf "  Invalid answer.\n"
        done

        local -A _seen=()
        for _host in "${_current[@]}"; do
            [ -n "${_seen[$_host]:-}" ] || _result_entries+=("${_user}@${_host}")
            _seen[$_host]=1
        done
        unset _seen
    done
    set +f

    _value_out="${_result_entries[*]}"
}

# Succeeds if <username> may log in from <ip> under the given AllowUsers value.
_sshd_keeps_access() {
    local _username="$1" _ip="$2" _value="$3"
    local _entry _entries=() _sources=()

    read -ra _entries <<<"$_value"
    for _entry in "${_entries[@]}"; do
        [ "${_entry%@*}" = "$_username" ] && _sources+=("${_entry##*@}")
    done

    _sshd_ip_covered "$_ip" "${_sources[@]}"
}

_sshd_restore() {
    local _backup_dir="$1" _f _files
    mapfile -t _files < <(_sshd_config_files)
    for _f in "${_files[@]}"; do
        [ -f "$_backup_dir/${_f##*/}" ] && sudo cp -p "$_backup_dir/${_f##*/}" "$_f"
    done
}

_sshd_restart() {
    if sudo systemctl is-active --quiet sshd 2>/dev/null; then
        sudo systemctl restart sshd
    else
        sudo systemctl restart ssh
    fi
}

# Writes the new settings to all affected files. Returns non-zero on failure.
_sshd_write_config() {
    local _value="$1" _f _files

    mapfile -t _files < <(_sshd_config_files)
    for _f in "${_files[@]}"; do
        if [ "$_f" = "$_SSHD_CONFIG" ]; then
            _sshd_set_directive "$_f" PermitRootLogin no true || return 1
            _sshd_set_directive "$_f" PasswordAuthentication no true || return 1
            _sshd_set_directive "$_f" AllowUsers "$_value" true || return 1
        else
            # AllowUsers lines accumulate across files, so drop-ins must lose theirs
            _sshd_set_directive "$_f" AllowUsers "" false || return 1
        fi

        if [ "${_f##*/}" = "50-cloud-init.conf" ]; then
            _sshd_set_directive "$_f" PasswordAuthentication no true || return 1
        fi
    done
}

sshd_configure() {
    local -n _result="${1}"
    local _username="${2}"
    local _allow_skip="${3:-false}"
    local _setup_keys="${4:-false}"

    _result="false"

    clear

    local _options="1) yes\n"
    local _prompt_hint="(1)"
    if [ "$_allow_skip" = "true" ]; then
        _options+="2) no (skip)\n"
        _prompt_hint="(1/2)"
    fi

    local description_text_array=(
        "$(center_heading_text "SSH Server Configuration")\n\n"

        "We will now harden the SSH daemon by applying the following settings to\n"
        "${_SSHD_CONFIG}:\n\n"

        "    PermitRootLogin no\n"
        "    PasswordAuthentication no\n"
        "    AllowUsers user@address (users locked to IPs or CIDR ranges; accounts\n"
        "    such as git can be allowed from any address)\n\n"

        "You will be asked about each user. Nothing is changed until the end.\n\n"

        "Ready to apply SSH configuration changes?\n\n"
        "${_options}"
    )

    print_message_array "${main_banner_text_array[@]}"
    print_message_array "${task_description_text_array[@]}"
    print_message_array "${description_text_array[@]}"

    local _sshd_answer
    read -p "Possible answers ${_prompt_hint}: " _sshd_answer

    case $_sshd_answer in
    1) log_answer "Applying SSH config changes" "yes" ;;
    2)
        if [ "$_allow_skip" = "true" ]; then
            clear
            log_answer "SSH config check" "skipped"
            _result="true"
        else
            echo "Invalid answer, please enter (1)"
        fi
        return
        ;;
    *)
        echo "Invalid answer, please enter ${_prompt_hint}"
        return
        ;;
    esac

    if ! command -v python3 &>/dev/null; then
        log_answer "SSH config" "aborted — python3 not found"
        wait_for_input "python3 is required to validate addresses. Press any key..."
        return
    fi

    local _client_ip
    _client_ip=$(_sshd_client_ip)
    if [ -n "$_client_ip" ]; then
        printf "\nYou are connected from \e[1m%s\e[0m\n" "$_client_ip"
    else
        printf "\nCould not detect your IP address (not connected over SSH?).\n"
    fi

    local _allow_users_value
    _sshd_build_allow_users _allow_users_value "$_username" "$_client_ip"

    printf "\nNew AllowUsers list:\n\n"
    local _list
    read -ra _list <<<"$_allow_users_value"
    printf '    %s\n' "${_list[@]}"
    printf "\n"

    local _confirm
    if [ -n "$_client_ip" ] && ! _sshd_keeps_access "$_username" "$_client_ip" "$_allow_users_value"; then
        printf "\e[1mWARNING:\e[0m '%s' could NOT log in from your current IP %s.\n" \
            "$_username" "$_client_ip"
        read -r -p "Type 'lockout' to apply anyway: " _confirm
        [ "$_confirm" = "lockout" ] || { log_answer "SSH config" "aborted — would lock out operator"; return; }
    else
        read -r -p "Apply this list? [y/N]: " _confirm
        [[ "${_confirm,,}" == y* ]] || { log_answer "SSH config" "aborted by operator"; return; }
    fi

    if [ "$_setup_keys" = "true" ]; then
        wait_for_input "Press any key when you are ready to add your SSH public key..."
        nano ~/.ssh/authorized_keys
        log_answer "SSH authorized_keys" "configured"
    fi

    local _backup_dir _f _files
    mapfile -t _files < <(_sshd_config_files)
    _backup_dir="${_SSHD_CONFIG%/*}/gws-backup-$(date +%Y%m%d_%H%M%S)"
    sudo mkdir -p "$_backup_dir" || return
    for _f in "${_files[@]}"; do
        sudo cp -p "$_f" "$_backup_dir/" || return
    done

    if ! _sshd_write_config "$_allow_users_value" || ! sudo sshd -t; then
        _sshd_restore "$_backup_dir"
        log_answer "SSH config" "failed validation — restored"
        wait_for_input "The new config is invalid, the old one was restored. Press any key..."
        return
    fi
    log_answer "PermitRootLogin" "no"
    log_answer "PasswordAuthentication" "no"
    log_answer "AllowUsers" "${_allow_users_value}"

    wait_for_input "Press any key to restart the SSH service..."

    if ! _sshd_restart; then
        _sshd_restore "$_backup_dir"
        _sshd_restart
        log_answer "SSH service" "restart failed — restored"
        wait_for_input "SSH did not restart, the old config was restored. Press any key..."
        return
    fi
    log_answer "SSH service" "restarted"

    printf "\nKeep this session open. In a NEW terminal, log in to this server now.\n"
    printf "Without a 'yes' within %s seconds the old config is restored.\n\n" "$_SSHD_CONFIRM_TIMEOUT"

    _confirm=""
    read -r -t "$_SSHD_CONFIRM_TIMEOUT" -p "Did the new login work? (yes/no): " _confirm
    printf "\n"

    if [[ "${_confirm,,}" != "y" && "${_confirm,,}" != "yes" ]]; then
        _sshd_restore "$_backup_dir"
        _sshd_restart
        log_answer "SSH config" "new login not confirmed — restored"
        wait_for_input "The old config was restored. Press any key..."
        return
    fi

    log_answer "SSH login test" "confirmed (backup: ${_backup_dir})"
    _result="true"
}
